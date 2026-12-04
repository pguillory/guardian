defmodule Guardian.Query.SegmentPruningTest do
  # Queries skip stored segments whose column ranges no row passing the WHERE can lie
  # in (`Guardian.Query.Pruning`), and return exactly the rows they return without
  # skipping.
  use ExUnit.Case, async: true

  alias Guardian.AST.Node.Statements.SelectStatement
  alias Guardian.Test.Query

  # Each group becomes its own persisted segment, except the last, which stays
  # writable. Days 1 to 4 hold string timestamps; one segment holds numbers, one mixes
  # them with strings, nulls and lists, and one lacks the column.
  defp groups do
    day = fn d, i -> "2026-11-0#{d} #{String.pad_leading("#{i}", 2, "0")}:00:00" end

    [
      for(i <- 0..23, do: %{"id" => 100 + i, "timestamp" => day.(1, i)}),
      for(i <- 0..23, do: %{"id" => 200 + i, "timestamp" => day.(2, i)}),
      for(i <- 0..23, do: %{"id" => 300 + i, "timestamp" => day.(3, i)}),
      for(i <- 0..9, do: %{"id" => 400 + i, "timestamp" => 1_000 + i}),
      [
        %{"id" => 500, "timestamp" => "2026-11-02 12:30:00"},
        %{"id" => 501, "timestamp" => 1_005.5},
        %{"id" => 502},
        %{"id" => 503, "timestamp" => ["2026-11-02 00:00:00"]},
        %{"id" => 504, "timestamp" => true},
      ],
      for(i <- 0..4, do: %{"id" => 600 + i}),
      # Writable: never skipped, also when its rows can't match.
      for(i <- 0..23, do: %{"id" => 700 + i, "timestamp" => day.(4, i)}),
    ]
  end

  setup_all do
    table = Guardian.Test.Tables.unique_table("segment_pruning")
    [writable | persisted] = Enum.reverse(groups())

    for group <- Enum.reverse(persisted) do
      results = Guardian.Engine.ingest_events(table, group)
      assert Enum.all?(results, &match?({:ok, _row}, &1))
      :ok = Guardian.Test.Segments.await_persisted(table)
    end

    results = Guardian.Engine.ingest_events(table, writable)
    assert Enum.all?(results, &match?({:ok, _row}, &1))
    %{table: table}
  end

  # The IDs a query returns, and how many of the table's segments it reads.
  defp run(table, where) do
    sql = "SELECT id FROM #{table} WHERE #{where} ORDER BY id LIMIT 10000"
    ids = sql |> Query.run_sql() |> Enum.map(fn [id] -> id end)

    %SelectStatement{} = statement = Query.resolve_sql(sql)

    [conditions] =
      for {:from, _table, conditions} <- Guardian.Query.Planner.query_plan(statement),
          do: conditions

    read =
      table
      |> Guardian.Storage.segment_ids()
      |> Enum.count(&Guardian.Query.Evaluation.may_match?(&1, conditions))

    {ids, read}
  end

  # The same WHERE, hidden from pruning behind NOT NOT (which keeps true, false and
  # null as they are), so every segment is read.
  defp unpruned(table, where) do
    "SELECT id FROM #{table} WHERE NOT NOT (#{where}) ORDER BY id LIMIT 10000"
    |> Query.run_sql()
    |> Enum.map(fn [id] -> id end)
  end

  test "the table has one segment per group", %{table: table} do
    assert length(Guardian.Storage.segment_ids(table)) == length(groups())
  end

  for {where, expected_read} <- [
        {"timestamp >= '2026-11-03 00:00:00'", 2},
        {"timestamp > '2026-11-02 23:00:00'", 2},
        {"timestamp < '2026-11-02 00:00:00'", 2},
        {"timestamp <= '2026-11-02 00:00:00'", 3},
        {"'2026-11-02 05:00:00' <= timestamp AND timestamp < '2026-11-02 13:00:00'", 3},
        {"timestamp BETWEEN '2026-11-02 05:00:00' AND '2026-11-02 06:00:00'", 2},
        {"timestamp BETWEEN '2026-11-02 05:00:00' AND '2026-11-02 06:00:00' AND id > 0", 2},
        {"timestamp > '2026-12-01'", 1},
        {"timestamp > 1004", 3},
        {"timestamp >= 1005.5", 3},
        {"timestamp < 1000", 1},
        {"timestamp > '2026-11-01' OR id = 600", 7},
        {"timestamp >= date_sub('2026-11-03 01:00:00', INTERVAL 1 HOUR)", 2},
        {"timestamp > date_sub(now(), INTERVAL 1 HOUR)", 1},
        {"timestamp < now()", 5},
        {"nope > 1", 1},
        {"timestamp > null", 7},
        {"(id >= 300 AND id < 302) AND timestamp < '2026-11-04'", 2},
      ] do
    test "WHERE #{where} reads #{expected_read} segments and returns every matching row",
         %{table: table} do
      where = unquote(where)
      {ids, read} = run(table, where)
      assert ids == unpruned(table, where)
      assert read == unquote(expected_read)
    end
  end

  test "rows are filtered with the same now() the segments were skipped with", %{
    table: table,
  } do
    # Every timestamp is in the past, so nothing passes and only the writable segment
    # is read.
    assert run(table, "timestamp >= now()") == {[], 1}
  end

  test "the query reads only the segments the conditions allow", %{table: table} do
    # Observed through the public segment_row_count/1, which reading a segment calls
    # first, with a trace session of its own so other tests' tracing can't interfere.
    ids = Guardian.Storage.segment_ids(table)
    session = :trace.session_create(:segment_pruning_test, self(), [])

    try do
      1 = :trace.function(session, {Guardian.Storage, :segment_row_count, 1}, true, [:global])
      :trace.process(session, :all, true, [:call])

      assert [[_count]] =
               Query.run_sql(
                 "SELECT count() FROM #{table} WHERE timestamp >= '2026-11-03 00:00:00'"
               )

      # Every trace message generated so far is in the mailbox once this arrives.
      ref = :erlang.trace_delivered(:all)
      assert_receive {:trace_delivered, :all, ^ref}, 5_000

      read =
        Stream.repeatedly(fn ->
          receive do
            {:trace, _pid, :call, {Guardian.Storage, :segment_row_count, [id]}} -> id
          after
            0 -> :done
          end
        end)
        |> Enum.take_while(&(&1 != :done))
        |> Enum.filter(&(&1 in ids))

      # Day 3's segment and the writable one.
      assert length(read) == 2
    after
      :trace.session_destroy(session)
    end
  end

  test "aggregates over a window match the unpruned query", %{table: table} do
    where = "timestamp >= '2026-11-02 06:00:00' AND timestamp < '2026-11-03 06:00:00'"
    sql = fn w -> "SELECT count(), min(id), max(id) FROM #{table} WHERE #{w}" end
    assert Query.run_sql(sql.(where)) == Query.run_sql(sql.("NOT NOT (#{where})"))
    # Day 2 from 06:00 (18 rows), day 3 to 05:00 (6), and the mixed segment's 12:30.
    assert [[25, 206, 500]] = Query.run_sql(sql.(where))

    grouped = fn w ->
      "SELECT substr(timestamp, 1, 10) AS d, count() FROM #{table} WHERE #{w} " <>
        "GROUP BY d ORDER BY d"
    end

    assert Query.run_sql(grouped.(where)) == Query.run_sql(grouped.("NOT NOT (#{where})"))
  end

  test "the planner puts the conditions on the FROM step and the folded bound in the WHERE",
       %{table: table} do
    %SelectStatement{} =
      statement =
      Query.resolve_sql("SELECT id FROM #{table} WHERE timestamp > 1 + 2 AND id < 'x'")

    assert [{:from, _from, [{"timestamp", :gt, 3}, {"id", :lt, "x"}]} | steps] =
             Guardian.Query.Planner.query_plan(statement)

    assert Enum.any?(steps, fn
             {:select_where, _select, where} ->
               Guardian.AST.unparse(where) == "timestamp > 3 AND id < 'x'"

             _step ->
               false
           end)
  end

  test "a segment gone before its range is read fails the query, naming it" do
    missing = Guardian.SegmentID.generate()

    assert_raise Guardian.Query.Error, ~r/segment #{missing} became unavailable/, fn ->
      Guardian.Query.Evaluation.may_match?(missing, [{"timestamp", :gt, "a"}])
    end
  end

  test "a query on the schema table keeps its WHERE as written" do
    %SelectStatement{} =
      statement = Query.resolve_sql("SELECT key FROM schema WHERE table < now()")

    plan = Guardian.Query.Planner.query_plan(statement)
    assert {:from, _schema, []} = List.first(plan)

    assert Enum.any?(plan, fn
             {:select_where, _select, where} -> Guardian.AST.unparse(where) == "table < now()"
             _step -> false
           end)
  end

  test "a query without FROM, or on the schema table, is not affected", %{table: table} do
    assert Query.run_sql("SELECT 1 WHERE 2 > 1") == [[1]]

    assert Query.run_sql(
             "SELECT key FROM schema WHERE table >= '#{table}' AND table <= '#{table}' ORDER BY key"
           ) == [["id"], ["timestamp"]]
  end
end
