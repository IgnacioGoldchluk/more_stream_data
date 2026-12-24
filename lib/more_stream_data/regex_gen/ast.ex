defmodule MoreStreamData.RegexGen.AST do
  @moduledoc false
  alias MoreStreamData.RegexGen.Tokenizer

  @delimiters [:line_start, :line_end, :string_start, :string_end]

  @type ast ::
          {:literal, list(non_neg_integer())}
          | Tokenizer.character_class()
          | {:concat, [ast()]}
          | {:union, [ast()]}
          | :empty
          | :any_character
          | :line_start
          | :line_end
          | :string_start
          | :string_end
          | Tokenizer.meta_sequence()
          | {:quantifier, Tokenizer.special_quantifier() | Tokenizer.range_quantifier(),
             :greedy | :lazy | :possessive, ast()}

  @doc """
  Converts a tokenized regex to an AST that can later be used as a seed for
  a `StreamData` strategy
  """
  @spec parse([Tokenizer.token()]) :: ast()
  def parse(tokens) do
    case tokens |> build_queue_and_stack() |> reduce_all() do
      [result] -> normalize(result)
      [] -> :empty
    end
  end

  defp build_queue_and_stack(tokens), do: Enum.reduce(tokens, {[], []}, &handle_token/2)

  defp handle_token(token, {output_queue, operator_stack}) do
    if operand?(token) do
      {[token | output_queue], operator_stack}
    else
      case token do
        {:quantifier, range, kind} ->
          [expr | rest] = output_queue
          {[{:quantifier, range, kind, expr} | rest], operator_stack}

        :lparen ->
          {output_queue, [:lparen | operator_stack]}

        :rparen ->
          reduce_until_lparen(output_queue, operator_stack)

        op when op in [:union, :concat] ->
          push_operator(op, output_queue, operator_stack)
      end
    end
  end

  defp push_operator(operator, output_queue, operator_stack) do
    {output_queue, operator_stack} = reduce_operators(output_queue, operator_stack, operator)
    {output_queue, [operator | operator_stack]}
  end

  defp reduce_operators(output_queue, [] = stack, _op), do: {output_queue, stack}
  defp reduce_operators(output_queue, [:lparen | _] = stack, _op), do: {output_queue, stack}

  defp reduce_operators(output_queue, [top | rest] = operator_stack, incoming_op) do
    if precedence(top) >= precedence(incoming_op) do
      reduce_operators(apply_operator(top, output_queue), rest, incoming_op)
    else
      {output_queue, operator_stack}
    end
  end

  # Everything that came before `:lparen` became a single expression
  defp reduce_until_lparen(output_queue, [:lparen | rest]), do: {output_queue, rest}

  defp reduce_until_lparen(output_queue, [op | rest] = _operator_stack) do
    reduce_until_lparen(apply_operator(op, output_queue), rest)
  end

  # Since they are pushed in reverse order, we have the "right" side first. For example
  # "abc" gets pushed as [a] -> [b,a] -> [c,b,a] therefore the right side is the top element
  # This is not important for :union since it's commutative, but :concat must preserve the
  # correct order
  defp apply_operator(:concat, [right, left | rest]), do: [{:concat, {left, right}} | rest]
  defp apply_operator(:union, [right, left | rest]), do: [{:union, {left, right}} | rest]

  defp reduce_all({output_queue, operator_stack}) do
    Enum.reduce(operator_stack, output_queue, &apply_operator/2)
  end

  defp normalize({:concat, _} = node) do
    parts =
      node
      |> flatten_concat([])
      |> Enum.map(&normalize/1)
      |> Enum.reject(&(&1 == :empty))
      |> collapse_adjacent_literals()

    case parts do
      [] -> :empty
      [single] -> single
      many -> {:concat, many}
    end
  end

  defp normalize({:union, _} = node) do
    branches =
      node
      |> flatten_union([])
      |> Enum.map(&normalize/1)

    case branches do
      [single] -> single
      many -> {:union, many}
    end
  end

  defp normalize({:literal, value}), do: {:literal, to_list(value)}

  defp normalize({:quantifier, val, type, subpattern}) do
    {:quantifier, val, type, normalize(subpattern)}
  end

  defp normalize(other), do: other

  defp flatten_concat({:concat, {left, right}}, acc) do
    flatten_concat(left, flatten_concat(right, acc))
  end

  defp flatten_concat(node, acc), do: [node | acc]

  defp flatten_union({:union, {left, right}}, acc) do
    flatten_union(left, flatten_union(right, acc))
  end

  defp flatten_union(node, acc), do: [node | acc]

  defp collapse_adjacent_literals(parts), do: collapse_adjacent_literals(parts, [])

  defp collapse_adjacent_literals([], acc), do: Enum.reverse(acc)

  defp collapse_adjacent_literals([{:literal, r} | rest], [{:literal, l} | acc_tail]) do
    collapse_adjacent_literals(rest, [{:literal, l ++ r} | acc_tail])
  end

  defp collapse_adjacent_literals([head | rest], acc) do
    collapse_adjacent_literals(rest, [head | acc])
  end

  defp operand?({:literal, _}), do: true
  defp operand?(:empty), do: true
  defp operand?(:any_character), do: true
  defp operand?({:meta_sequence, _}), do: true
  defp operand?({:character_class, _, _}), do: true
  defp operand?(char) when char in @delimiters, do: true
  defp operand?(_), do: false

  defp precedence(:concat), do: 2
  defp precedence(:union), do: 1

  defp to_list(c) when is_list(c), do: c
  defp to_list(c) when is_integer(c), do: [c]
end
