defmodule Guardian.Query.Pruning do
  # Internal to Query: the Planner prepares a statement's WHERE with `prepare/1`, and
  # the Executor asks `may_match?/2` before reading each stored segment.
  @moduledoc false

  # Skipping segments no row of which can satisfy a SELECT's WHERE.
  #
  # Each AND-ed conjunct of the WHERE (through parentheses) that compares a column with
  # a constant, `column <, <=, >, >= constant` either way round or `column BETWEEN
  # constant AND constant`, becomes a condition `{key, op, value}`, read as
  # `column op value` with `op` one of `:lt`, `:le`, `:gt`, `:ge`. A row passes WHERE
  # only if every conjunct is true for it, so a segment where some condition is true for
  # no row can be skipped.
  #
  # The comparison operators are true only for two numbers or two strings (Erlang
  # order: strings byte by byte), and null otherwise. So a condition with a number
  # constant can hold only within the segment's number range, and one with a string
  # constant only within its string range; any other constant (null, a boolean, a list)
  # gives no condition and stays as written, and the segment is read.
  #
  # A constant is an expression with no column, aggregate or random function: a literal,
  # or something like `date_sub(now(), INTERVAL 1 HOUR)`. It is evaluated once here and
  # the result replaces the expression in the WHERE, so the rows are filtered with the
  # same value the segments were skipped with. That is what makes a bound on `now()`
  # safe: evaluated per row, a later `now()` would match rows the skipped segments held.

  alias Guardian.AST
  alias Guardian.AST.Node.AggregateFunctionCall
  alias Guardian.AST.Node.FunctionCall
  alias Guardian.AST.Node.Identifier
  alias Guardian.AST.Node.Literal
  alias Guardian.AST.Node.Operators.AndOperator
  alias Guardian.AST.Node.Operators.BetweenOperator
  alias Guardian.AST.Node.Operators.GreaterThanOperator
  alias Guardian.AST.Node.Operators.GreaterThanOrEqualOperator
  alias Guardian.AST.Node.Operators.LessThanOperator
  alias Guardian.AST.Node.Operators.LessThanOrEqualOperator
  alias Guardian.AST.Node.Parentheses
  alias Guardian.AST.Node.Splat
  alias Guardian.Query.Evaluation
  alias Guardian.Query.Evaluation.SegmentSnapshot
  alias Guardian.Storage.Column

  @type op :: :lt | :le | :gt | :ge
  @type condition :: {String.t(), op(), number() | String.t()}

  @doc """
  Returns the WHERE with its constant bounds evaluated in place, and the conditions a
  segment's rows must be able to meet. A nil WHERE gives `{nil, []}`.
  """
  @spec prepare(struct() | nil) :: {struct() | nil, [condition()]}
  def prepare(nil) do
    {nil, []}
  end

  def prepare(where_expr) do
    conjunct(where_expr)
  end

  defp conjunct(%AndOperator{left: left, right: right} = expr) do
    {left, conditions1} = conjunct(left)
    {right, conditions2} = conjunct(right)
    {%{expr | left: left, right: right}, conditions1 ++ conditions2}
  end

  defp conjunct(%Parentheses{expr: inner} = expr) do
    {inner, conditions} = conjunct(inner)
    {%{expr | expr: inner}, conditions}
  end

  defp conjunct(%BetweenOperator{left: %Identifier{name: key}} = expr) do
    {min_expr, conditions1} = bound(expr.min_expr, key, :ge)
    {max_expr, conditions2} = bound(expr.max_expr, key, :le)
    {%{expr | min_expr: min_expr, max_expr: max_expr}, conditions1 ++ conditions2}
  end

  defp conjunct(%module{left: left, right: right} = expr)
       when module in [
              LessThanOperator,
              LessThanOrEqualOperator,
              GreaterThanOperator,
              GreaterThanOrEqualOperator,
            ] do
    case {left, right} do
      {%Identifier{name: key}, _} ->
        {right, conditions} = bound(right, key, op(module))
        {%{expr | right: right}, conditions}

      {_, %Identifier{name: key}} ->
        {left, conditions} = bound(left, key, flip(op(module)))
        {%{expr | left: left}, conditions}

      _ ->
        {expr, []}
    end
  end

  defp conjunct(expr) do
    {expr, []}
  end

  defp op(LessThanOperator) do
    :lt
  end

  defp op(LessThanOrEqualOperator) do
    :le
  end

  defp op(GreaterThanOperator) do
    :gt
  end

  defp op(GreaterThanOrEqualOperator) do
    :ge
  end

  # `constant op column` is `column flip(op) constant`.
  defp flip(:lt) do
    :gt
  end

  defp flip(:le) do
    :ge
  end

  defp flip(:gt) do
    :lt
  end

  defp flip(:ge) do
    :le
  end

  # The bound expression, replaced by its value when it is a constant, and the
  # condition it gives.
  defp bound(expr, key, op) do
    with true <- constant?(expr),
         {:ok, value} when is_number(value) or is_binary(value) <- fold(expr) do
      {%Literal{value: value}, [{key, op, value}]}
    else
      _ -> {expr, []}
    end
  end

  defp constant?(expr) do
    {_expr, constant?} =
      AST.prewalk(expr, true, fn
        %Identifier{} = expr, _acc ->
          {expr, false}

        %AggregateFunctionCall{} = expr, _acc ->
          {expr, false}

        %Splat{} = expr, _acc ->
          {expr, false}

        %FunctionCall{name: name, args: args} = expr, acc ->
          # random() and generate_uuid() give every row its own value, so one shared
          # value would change the query. now() is folded on purpose (see above).
          case Guardian.Query.Function.name_and_arity_to_mod(name, length(args)) do
            {:ok, Guardian.Query.Function.Random} when args == [] -> {expr, false}
            {:ok, Guardian.Query.Function.GenerateUUID} -> {expr, false}
            _ -> {expr, acc}
          end

        expr, acc ->
          {expr, acc}
      end)

    constant?
  end

  # Evaluates a constant expression on one row. Functions never raise on a value, so a
  # failure means a malformed statement, which the query reports when it evaluates the
  # expression as written per segment; here it only means no pruning.
  defp fold(expr) do
    snapshot = %SegmentSnapshot{columns: %{}, count: 1}
    [value] = snapshot |> Evaluation.eval(expr) |> Column.to_list()
    {:ok, value}
  rescue
    _exception -> :error
  catch
    _kind, _reason -> :error
  end

  @doc """
  Whether a segment may hold a row meeting every condition, given `ranges`, a function
  from a key to the segment's range of it (`Guardian.Storage.segment_range/2`'s
  `{:ok, range}` value): `:unknown`, or `%{numbers: {min, max}, strings: {min, max}}`.
  Each key's range is asked for at most once, and none when there are no conditions.
  """
  @spec may_match?([condition()], (String.t() -> map() | :unknown)) :: boolean()
  def may_match?(conditions, ranges) do
    conditions
    |> Enum.group_by(fn {key, _op, _value} -> key end)
    |> Enum.all?(fn {key, key_conditions} ->
      case ranges.(key) do
        :unknown ->
          true

        range ->
          Enum.all?(key_conditions, fn {_key, op, value} -> satisfiable?(range, op, value) end)
      end
    end)
  end

  defp satisfiable?(%{numbers: numbers}, op, value) when is_number(value) do
    in_range?(numbers, op, value)
  end

  defp satisfiable?(%{strings: strings}, op, value) when is_binary(value) do
    in_range?(strings, op, value)
  end

  defp in_range?({nil, nil}, _op, _value) do
    false
  end

  defp in_range?({min, _max}, :lt, value) do
    min < value
  end

  defp in_range?({min, _max}, :le, value) do
    min <= value
  end

  defp in_range?({_min, max}, :gt, value) do
    max > value
  end

  defp in_range?({_min, max}, :ge, value) do
    max >= value
  end
end
