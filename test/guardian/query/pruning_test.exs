defmodule Guardian.Query.PruningTest do
  use ExUnit.Case, async: true

  alias Guardian.Query.Pruning

  defp prepare(source) do
    {:ok, expr} = Guardian.AST.parse_expression(source)
    {expr, conditions} = Pruning.prepare(expr)
    {Guardian.AST.unparse(expr), conditions}
  end

  defp conditions(source) do
    source |> prepare() |> elem(1)
  end

  test "a column compared with a literal, either way round, is a condition" do
    assert conditions("t < 5") == [{"t", :lt, 5}]
    assert conditions("t <= 5") == [{"t", :le, 5}]
    assert conditions("t > 5") == [{"t", :gt, 5}]
    assert conditions("t >= 'a'") == [{"t", :ge, "a"}]
    assert conditions("5 < t") == [{"t", :gt, 5}]
    assert conditions("5 <= t") == [{"t", :ge, 5}]
    assert conditions("5 > t") == [{"t", :lt, 5}]
    assert conditions("5.5 >= t") == [{"t", :le, 5.5}]
    assert conditions("t BETWEEN 'a' AND 'b'") == [{"t", :ge, "a"}, {"t", :le, "b"}]
  end

  test "conditions come from every AND-ed conjunct, through parentheses, and nowhere else" do
    assert conditions("t > 1 AND (u < 2 AND x = 3)") == [{"t", :gt, 1}, {"u", :lt, 2}]
    assert conditions("(t > 1) AND t < 9") == [{"t", :gt, 1}, {"t", :lt, 9}]
    assert conditions("t > 1 OR t < 0") == []
    assert conditions("NOT t > 1") == []
    assert conditions("t = 1") == []
    assert conditions("t + 1 > 5") == []
    assert conditions("t > u") == []
    assert conditions("1 < 2") == []
  end

  test "a constant bound is evaluated once and replaces its expression" do
    assert prepare("t > 1 + 2") == {"t > 3", [{"t", :gt, 3}]}

    assert prepare("t >= date_sub('2026-12-03 10:00:00', INTERVAL 1 HOUR)") ==
             {"t >= '2026-12-03 09:00:00'", [{"t", :ge, "2026-12-03 09:00:00"}]}

    {source, [{"t", :gt, now}]} = prepare("t > date_sub(now(), INTERVAL 1 HOUR)")
    assert source == "t > '#{now}'"
    assert {:ok, _} = Guardian.Timestamp.from_string(now)

    {_source, [{"t", :lt, _today}]} = prepare("t < current_timestamp")
  end

  test "a bound with a column, an aggregate or a per-row random value is left alone" do
    assert prepare("t > random()") == {"t > random()", []}
    assert prepare("t > generate_uuid()") == {"t > generate_uuid()", []}
    assert prepare("t > u + 1") == {"t > u + 1", []}
    assert prepare("t > count()") == {"t > count()", []}
    # random(seed) is the same for the same seed.
    {_source, [{"t", :gt, value}]} = prepare("t > random(1)")
    assert is_float(value)
  end

  test "a bound that is not a number or string gives no condition and stays as written" do
    assert prepare("t > null") == {"t > null", []}
    assert prepare("t > true") == {"t > true", []}
    assert prepare("t > [1, 2]") == {"t > [1, 2]", []}
    assert prepare("t > 1 / 0") == {"t > 1 / 0", []}
  end

  test "a nil WHERE has no conditions" do
    assert Pruning.prepare(nil) == {nil, []}
  end

  describe "may_match?" do
    @range %{numbers: {10, 20}, strings: {"b", "d"}}

    defp may_match?(conditions, range \\ @range) do
      Pruning.may_match?(conditions, fn "t" -> range end)
    end

    test "a number condition holds only within the number range" do
      assert may_match?([{"t", :lt, 11}])
      refute may_match?([{"t", :lt, 10}])
      assert may_match?([{"t", :le, 10}])
      refute may_match?([{"t", :le, 9.5}])
      assert may_match?([{"t", :gt, 19.5}])
      refute may_match?([{"t", :gt, 20}])
      assert may_match?([{"t", :ge, 20.0}])
      refute may_match?([{"t", :ge, 21}])
      refute may_match?([{"t", :gt, 1}], %{@range | numbers: {nil, nil}})
    end

    test "a string condition holds only within the string range" do
      assert may_match?([{"t", :lt, "ba"}])
      refute may_match?([{"t", :lt, "b"}])
      assert may_match?([{"t", :le, "b"}])
      assert may_match?([{"t", :gt, "c"}])
      refute may_match?([{"t", :gt, "d"}])
      assert may_match?([{"t", :ge, "d"}])
      refute may_match?([{"t", :ge, "da"}])
      # Numbers never satisfy a string bound, nor strings a number bound.
      refute may_match?([{"t", :gt, "a"}], %{@range | strings: {nil, nil}})
    end

    test "every condition must be satisfiable; a key's range is asked for once" do
      refute may_match?([{"t", :gt, 5}, {"t", :gt, 25}])
      assert may_match?([{"t", :gt, 5}, {"t", :lt, 25}])

      parent = self()

      assert Pruning.may_match?([{"t", :gt, 5}, {"t", :lt, 25}], fn key ->
               send(parent, {:asked, key})
               @range
             end)

      assert_received {:asked, "t"}
      refute_received {:asked, "t"}
    end

    test "an unknown range, or no conditions, may match" do
      assert may_match?([{"t", :gt, 1000}], :unknown)
      assert Pruning.may_match?([], fn _key -> flunk("asked") end)
    end
  end
end
