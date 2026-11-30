defmodule Guardian.Aggregation.CountDistinct do
  # HyperLogLog at precision 8, with fixed 256-byte bitstring registers, for queries
  # and counters alike.
  @precision 8

  require Hypex

  # The state keeps hypex 1.x's sketch shape, {Hypex.Bitstring, 8, registers}, though
  # hypex 2 wraps the same registers in a record. TRACK counters share states between
  # nodes, so nodes on either side of the hypex 2 upgrade can merge each other's
  # (docs/changes/hypex-2.md).
  @tag Hypex.Bitstring

  def empty do
    from_hypex(Hypex.new(@precision, Hypex.Register.Bitstring))
  end

  # Null is not a value, as in standard SQL's COUNT(DISTINCT x).
  def start(nil) do
    empty()
  end

  def start(value) do
    from_hypex(Hypex.update(to_hypex(empty()), value))
  end

  def merge(sketch1, sketch2) do
    from_hypex(Hypex.merge(to_hypex(sketch1), to_hypex(sketch2)))
  end

  def finish(sketch) do
    Hypex.cardinality(to_hypex(sketch)) |> round()
  end

  defp to_hypex({@tag, @precision, registers}) do
    Hypex.hypex(mod: Hypex.Register.Bitstring, width: @precision, register: registers)
  end

  defp from_hypex(
         Hypex.hypex(mod: Hypex.Register.Bitstring, width: @precision, register: registers)
       ) do
    {@tag, @precision, registers}
  end
end
