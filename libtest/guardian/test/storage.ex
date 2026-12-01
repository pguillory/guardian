defmodule Guardian.Test.Storage do
  @moduledoc """
  Whole-table Storage helpers for tests: appending a nested row and the expensive
  whole-table reads. They read this node's segments through Storage internals
  (`lib/guardian/storage/AGENTS.md`); tests on a peer call them there with `:erpc`.
  Like Storage's own callers, each segment read waits at most 5 s, and a failed read
  exits naming only the reason's kind, so the exit carries none of the segment's rows.
  """

  alias Guardian.Storage
  alias Guardian.Storage.Column
  alias Guardian.Storage.Flattening
  alias Guardian.Storage.Segment

  @doc """
  Appends a row (a map or keyword list, possibly nested), flattening it into
  dot-notation keys first. Raises `ArgumentError` if a segment refuses a value.
  """
  def append(table, row) when is_binary(table) do
    Storage.append_flattened(table, Flattening.flatten_event(Map.new(row)))
  end

  @doc "Every row of `table` on this node, as flat maps without nil values, sorted."
  def dump_table(table) when is_binary(table) do
    Storage.segment_ids(table)
    |> Enum.flat_map(fn segment_id ->
      {:ok, segment} = Storage.get_segment(segment_id)
      count = ok!(Segment.count(segment, Segment.storage_read_timeout()))
      keys = ok!(Segment.keys(segment, Segment.storage_read_timeout()))
      events = List.duplicate(%{}, count)

      Enum.reduce(keys, events, fn key, events ->
        column = ok!(Segment.get_column(segment, key, Segment.storage_read_timeout()))
        values = column |> Column.to_list() |> Flattening.pad(count, nil)

        SuperList.map(events, values, fn
          event, nil -> event
          event, value -> Map.put(event, key, value)
        end)
      end)
    end)
    |> Enum.sort()
  end

  @doc """
  The number of rows in `table` on this node. A segment deleted or expired during the
  count is skipped, since its rows are gone. One that does not answer within 5 s, or
  crashes, exits the caller with `{:segment_unavailable, kind}`.
  """
  def table_row_count(table) when is_binary(table) do
    Storage.segment_ids(table)
    |> Enum.reduce(0, fn segment_id, count ->
      result =
        case Storage.get_segment(segment_id) do
          {:ok, segment} -> Segment.count(segment, Segment.storage_read_timeout())
          {:error, :not_found} -> {:error, {:segment_unavailable, :not_found}}
        end

      case result do
        {:ok, segment_count} ->
          count + segment_count

        {:error, {:segment_unavailable, reason}} ->
          if reason in [:not_found, :noproc] or normal_exit?(reason) do
            count
          else
            Segment.exit_unavailable(reason)
          end
      end
    end)
  end

  # A deliberate stop (deletion or expiry) rather than a crash.
  defp normal_exit?(reason) when reason in [:normal, :shutdown] do
    true
  end

  defp normal_exit?({:shutdown, _}) do
    true
  end

  defp normal_exit?(_reason) do
    false
  end

  defp ok!({:ok, value}) do
    value
  end

  defp ok!({:error, {:segment_unavailable, reason}}) do
    Segment.exit_unavailable(reason)
  end
end
