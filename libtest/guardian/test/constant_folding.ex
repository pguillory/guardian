defmodule Guardian.Test.ConstantFolding do
  @moduledoc """
  Folds constant subexpressions into literals (`x + (1 + 2)` becomes `x + 3`), leaving
  identifiers and non-deterministic functions unevaluated. Queries do no general
  folding: constants are evaluated per segment as constant columns (except a WHERE's
  bounds on a column, `Guardian.Query.Pruning`). `Guardian.Query.EvaluationTestCase`
  uses this to cross-check that folding first gives the same result, so a function
  that is not deterministic must be listed in `@non_deterministic_functions`.
  """

  alias Guardian.AST
  alias Guardian.AST.Node.Operators.ListLiteral
  alias Guardian.Query.Constant
  alias Guardian.Query.Eval

  @non_deterministic_functions [
    {"curdate", 0},
    {"curtime", 0},
    {"current_date", 0},
    {"current_timestamp", 0},
    {"date", 0},
    {"generate_uuid", 0},
    {"now", 0},
    {"random", 0},
  ]

  @doc "Folds `source` (expression text or an AST) and returns the same kind."
  def pre_eval(source) when is_binary(source) do
    {:ok, expr} = AST.parse_expression(source)

    expr
    |> pre_eval()
    |> AST.unparse()
  end

  def pre_eval(expr) do
    pre = fn
      %AST.Node.Identifier{} = expr, acc ->
        {expr, [false | acc]}

      %AST.Node.FunctionCall{name: name, args: args} = expr, acc
      when {name, length(args)} in @non_deterministic_functions ->
        {expr, [false | acc]}

      expr, acc ->
        {expr, [true | acc]}
    end

    post = fn
      expr, [true | acc] ->
        %Constant{value: value, count: 1} = Eval.eval(expr, %{})
        expr = value_to_literal(value)
        {expr, acc}

      expr, [false, _ | acc] ->
        {expr, [false | acc]}
    end

    {expr, _} = AST.traverse(expr, [true], pre, post)
    expr
  end

  defp value_to_literal(value) do
    true = Guardian.Storage.Value.valid?(value)

    if is_list(value) do
      %ListLiteral{exprs: Enum.map(value, &value_to_literal/1)}
    else
      %AST.Node.Literal{value: value}
    end
  end
end
