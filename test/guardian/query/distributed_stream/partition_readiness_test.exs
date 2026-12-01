defmodule Guardian.Query.DistributedStream.PartitionReadinessTest do
  # Starts a peer node. While a peer is connected every query in this VM fans out to
  # it, so this module must not run concurrently with other tests.
  use ExUnit.Case, async: false
  @moduletag :cluster
  import Guardian.Test.Query, only: [run_sql: 1]

  alias Guardian.Query.DistributedStream
  alias Guardian.Query.Executor

  # Guardian.Application's flag, set by prep_stop/1 when a node begins to stop.
  @stopping {Guardian.Application, :stopping}

  setup do
    %{peer_node: peer_node} = Guardian.Test.Cluster.single_peer()
    %{peer_node: peer_node, table: "partition_readiness_#{System.unique_integer([:positive])}"}
  end

  defp partition_nodes(partitions) do
    partitions |> Enum.map(fn {node, _} -> node end) |> Enum.uniq() |> Enum.sort()
  end

  test "a peer that has begun to stop gets no partitions", %{peer_node: peer_node} do
    assert partition_nodes(Executor.group_by_partitions()) == Enum.sort([node(), peer_node])

    # As a rolling deploy's prep_stop does: the peer is still connected and still
    # answers, but its Storage no longer counts as ready.
    :ok = :erpc.call(peer_node, :persistent_term, :put, [@stopping, true])
    refute :erpc.call(peer_node, Guardian.Storage, :ready?, [])
    assert Guardian.Cluster.connected_nodes() == [node()]

    assert partition_nodes(Executor.group_by_partitions()) == [node()]
    assert partition_nodes(DistributedStream.partitions()) == [node()]
  end

  test "GROUP BY and a random fan-out still answer while a peer stops", %{
    peer_node: peer_node,
    table: table,
  } do
    outcomes = Guardian.Engine.ingest_events(table, for(v <- 1..20, do: %{"k" => rem(v, 5)}))
    assert Enum.all?(outcomes, &match?({:ok, _}, &1))
    :ok = :erpc.call(peer_node, :persistent_term, :put, [@stopping, true])

    rows = run_sql("SELECT k, count() FROM #{table} GROUP BY k")
    assert Enum.sort(rows) == for(k <- 0..4, do: [k, 4])

    # An aggregate without GROUP BY ends in a plain stream, so its ORDER BY ... LIMIT
    # fans out at random over partitions/1 (after FROM, it reuses FROM's workers).
    assert run_sql("SELECT count() FROM #{table} ORDER BY 1 LIMIT 1") == [[20]]
  end
end
