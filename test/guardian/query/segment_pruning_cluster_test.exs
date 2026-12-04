defmodule Guardian.Query.SegmentPruningClusterTest do
  # Each node skips its own segments by their own ranges, and the query still returns
  # every matching row from both. Starts a peer node: while it is connected every query
  # in this VM fans out to it, so this module must not run concurrently with others.
  use ExUnit.Case, async: false
  @moduletag :cluster
  import Guardian.Test.Query, only: [run_sql: 1]

  setup_all do
    Guardian.Test.Cluster.single_peer()
  end

  defp ingest_persisted_on(node, table, events) do
    outcomes = :erpc.call(node, Guardian.Engine, :ingest_events, [table, events])
    assert Enum.all?(outcomes, &match?({:ok, _}, &1)), inspect(outcomes)
    :ok = :erpc.call(node, Guardian.Test.Segments, :await_persisted, [table])
  end

  defp hour(day, h) do
    "2026-11-0#{day} #{String.pad_leading("#{h}", 2, "0")}:00:00"
  end

  defp reads(node, table, conditions) do
    node
    |> :erpc.call(Guardian.Storage, :segment_ids, [table])
    |> Enum.count(&:erpc.call(node, Guardian.Query.Evaluation, :may_match?, [&1, conditions]))
  end

  test "each node skips the segments it holds that can't match", %{peer_node: peer} do
    table = Guardian.Test.Tables.unique_table("segment_pruning_cluster")

    # Days 1 and 2 on this node, days 2 and 3 on the peer: one segment per day each.
    for {node, day} <- [{node(), 1}, {node(), 2}, {peer, 2}, {peer, 3}] do
      events = for h <- 0..23, do: %{"node" => "#{node}", "timestamp" => hour(day, h)}
      ingest_persisted_on(node, table, events)
    end

    where = "timestamp >= '2026-11-02 12:00:00' AND timestamp < '2026-11-03 06:00:00'"
    sql = "SELECT node, timestamp FROM #{table} WHERE #{where} ORDER BY timestamp, node"

    assert run_sql(sql) ==
             run_sql(
               "SELECT node, timestamp FROM #{table} WHERE NOT NOT (#{where}) " <>
                 "ORDER BY timestamp, node"
             )

    assert length(run_sql(sql)) == 12 + 12 + 6

    conditions = [
      {"timestamp", :ge, "2026-11-02 12:00:00"},
      {"timestamp", :lt, "2026-11-03 06:00:00"},
    ]

    assert reads(node(), table, conditions) == 1
    assert reads(peer, table, conditions) == 2
  end
end
