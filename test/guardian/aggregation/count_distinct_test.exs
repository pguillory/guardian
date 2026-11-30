defmodule Guardian.Aggregation.CountDistinctTest do
  use Guardian.Query.EvaluationTestCase, async: true

  alias Guardian.Aggregation.CountDistinct

  require Hypex

  test "count_distinct" do
    assert eval_aggregate("count_distinct(x)", []) == 0
    assert eval_aggregate("count_distinct(x)", [[x: 1], [x: 2], [x: 3]]) == 3
    assert eval_aggregate("count_distinct(x)", [[x: 1], [x: 1], [x: 1]]) == 1
    assert eval_aggregate("count_distinct(x)", [[x: 1], [x: 2], [x: 1], [x: 2]]) == 2
  end

  test "count_distinct with strings" do
    assert eval_aggregate("count_distinct(x)", [[x: "a"], [x: "b"], [x: "a"]]) == 2
  end

  # As COUNT(DISTINCT x) in standard SQL, and like count(x).
  test "count_distinct skips null" do
    assert eval_aggregate("count_distinct(x)", [[x: 1], [x: nil], [x: 1]]) == 1
    assert eval_aggregate("count_distinct(x)", [[x: nil], [x: nil]]) == 0
  end

  test "large query cardinalities stay within a sanity bound of the estimate" do
    n = 20_000
    estimate = eval_aggregate("count_distinct(x)", Enum.map(1..n, &[x: &1]))
    assert abs(estimate - n) <= n * 0.25
  end

  # Golden values computed with hypex 1.1.1, before the move to 2.x. The sketch's
  # registers and estimate must not change across hypex versions: a change would
  # shift every count_distinct result and break merging with older sketches.
  test "sketch registers and estimates match the values hypex 1.1.1 produced" do
    cases = [
      {[], 0.0, "5341e6b2646979a70e57653007a1f310169421ec9bdd9f1a5648f75ade005af1"},
      {["x"], 1.0019582262108966,
       "6a7e233d6c89e0d60eb0968becfed106781cada71175ea61ca39f9fb5e93e3b7"},
      {Enum.map(1..10, &"v#{&1}"), 10.200552588083143,
       "02e521e36f5f9e2fa0927310316f2b97b87b6d30bb2496a2f8e7c4d1e6115ef6"},
      {Enum.to_list(1..1000), 925.1711508208525,
       "59c98c12abbca0ec94c0fac7b264c57626714dde9e7b843bcefd73fa6a4f6ef1"},
      {[1, 1.0, "1", nil, true, [1, 2], %{"a" => 1}], 6.0714308140329125,
       "ae409a234e113f9eb3f8e089f5fd26dbe8339a1859cc86fcd897b362e53b2aca"},
    ]

    for {values, cardinality, registers_sha256} <- cases do
      sketch = Enum.reduce(values, Hypex.new(8, Hypex.Register.Bitstring), &Hypex.update(&2, &1))
      {:hypex, Hypex.Register.Bitstring, 8, registers} = sketch
      assert sha256(registers) == registers_sha256
      assert Hypex.cardinality(sketch) == cardinality
    end
  end

  # The state keeps hypex 1.x's shape, so a node still on hypex 1.x can merge it.
  test "merging matches the union hypex 1.1.1 produced, in its shape" do
    strings = sketch(Enum.map(1..10, &"v#{&1}"))
    integers = sketch(Enum.to_list(1..1000))
    merged = CountDistinct.merge(strings, integers)
    {Hypex.Bitstring, 8, registers} = merged
    assert sha256(registers) == "1b31885249b580ba23b09d10ae0435784853cdc7065e7532053763a4c84e238b"
    sketch = Hypex.hypex(Hypex.new(8, Hypex.Register.Bitstring), register: registers)
    assert Hypex.cardinality(sketch) == 941.139468006279
    assert CountDistinct.merge(integers, strings) == merged
  end

  defp sketch(values) do
    Enum.reduce(values, CountDistinct.empty(), &CountDistinct.merge(&2, CountDistinct.start(&1)))
  end

  defp sha256(binary) do
    :crypto.hash(:sha256, binary) |> Base.encode16(case: :lower)
  end
end
