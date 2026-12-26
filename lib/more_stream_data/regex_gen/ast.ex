defmodule MoreStreamData.RegexGen.AST do
  @moduledoc false
  alias MoreStreamData.RegexGen.Tokenizer

  @delimiters [:line_start, :line_end, :string_start, :string_end, :string_end_or_newline]
  @boundaries [:word_boundary, :non_word_boundary]

  @type ast ::
          {:literal, list(non_neg_integer())}
          | Tokenizer.character_class()
          | {:concat, [ast()]}
          | {:union, [ast()]}
          | {:capture, pos_integer(), ast()}
          | {:backref, pos_integer()}
          | {:scoped_flags, [atom()], [atom()], ast()}
          | {:lookahead, :positive, ast()}
          | {:lookbehind, :positive, ast()}
          | :empty
          | :any_character
          | :generic_newline
          | :word_boundary
          | :non_word_boundary
          | :line_start
          | :line_end
          | :string_start
          | :string_end
          | :string_end_or_newline
          | Tokenizer.meta_sequence()
          | Tokenizer.unicode_property()
          | Tokenizer.posix_class()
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
      handle_operator_token(token, output_queue, operator_stack)
    end
  end

  defp handle_operator_token({:quantifier, range, kind}, [expr | rest], operator_stack) do
    {[{:quantifier, range, kind, expr} | rest], operator_stack}
  end

  defp handle_operator_token(:rparen, output_queue, operator_stack) do
    reduce_until_group_start(output_queue, operator_stack)
  end

  defp handle_operator_token(op, output_queue, operator_stack) when op in [:union, :concat] do
    push_operator(op, output_queue, operator_stack)
  end

  defp handle_operator_token(group_open, output_queue, operator_stack) do
    {output_queue, [group_open | operator_stack]}
  end

  defp push_operator(operator, output_queue, operator_stack) do
    {output_queue, operator_stack} = reduce_operators(output_queue, operator_stack, operator)
    {output_queue, [operator | operator_stack]}
  end

  defp reduce_operators(output_queue, [] = stack, _op), do: {output_queue, stack}

  defp reduce_operators(output_queue, [top | rest] = operator_stack, incoming_op) do
    if not group_opener?(top) and precedence(top) >= precedence(incoming_op) do
      reduce_operators(apply_operator(top, output_queue), rest, incoming_op)
    else
      {output_queue, operator_stack}
    end
  end

  defp reduce_until_group_start(output_queue, [:lparen | rest]), do: {output_queue, rest}

  defp reduce_until_group_start([expr | q_rest], [{:capture_start, idx} | s_rest]) do
    {[{:capture, idx, expr} | q_rest], s_rest}
  end

  defp reduce_until_group_start([expr | q_rest], [{:scoped_flags_start, on, off} | s_rest]) do
    {[{:scoped_flags, on, off, expr} | q_rest], s_rest}
  end

  defp reduce_until_group_start([expr | q_rest], [{:lookahead_start, kind} | s_rest]) do
    {[{:lookahead, kind, expr} | q_rest], s_rest}
  end

  defp reduce_until_group_start([expr | q_rest], [{:lookbehind_start, kind} | s_rest]) do
    {[{:lookbehind, kind, expr} | q_rest], s_rest}
  end

  defp reduce_until_group_start(output_queue, [op | rest]) do
    reduce_until_group_start(apply_operator(op, output_queue), rest)
  end

  defp apply_operator(:concat, [right, left | rest]), do: [{:concat, {left, right}} | rest]
  defp apply_operator(:union, [right, left | rest]), do: [{:union, {left, right}} | rest]

  defp reduce_all({output_queue, operator_stack}) do
    Enum.reduce(operator_stack, output_queue, &apply_operator/2)
  end

  defp normalize({:concat, _} = node) do
    node
    |> flatten_concat([])
    |> Enum.map(&normalize/1)
    |> Enum.reject(&(&1 == :empty))
    |> collapse_adjacent_literals()
    |> case do
      [] -> :empty
      [single] -> single
      many -> {:concat, many}
    end
  end

  defp normalize({:union, _} = node) do
    node
    |> flatten_union([])
    |> Enum.map(&normalize/1)
    |> case do
      [single] -> single
      many -> {:union, many}
    end
  end

  defp normalize({:literal, value}), do: {:literal, to_list(value)}

  defp normalize({:quantifier, val, type, subpattern}) do
    {:quantifier, val, type, normalize(subpattern)}
  end

  defp normalize({:capture, idx, subpattern}) do
    {:capture, idx, normalize(subpattern)}
  end

  defp normalize({:scoped_flags, on, off, subpattern}) do
    case normalize(subpattern) do
      :empty -> :empty
      norm -> {:scoped_flags, on, off, norm}
    end
  end

  defp normalize({:lookahead, kind, subpattern}) do
    {:lookahead, kind, normalize(subpattern)}
  end

  defp normalize({:lookbehind, kind, subpattern}) do
    {:lookbehind, kind, normalize(subpattern)}
  end

  defp normalize(other), do: other

  defp flatten_concat({:concat, {l, r}}, acc), do: flatten_concat(l, flatten_concat(r, acc))
  defp flatten_concat(node, acc), do: [node | acc]

  defp flatten_union({:union, {l, r}}, acc), do: flatten_union(l, flatten_union(r, acc))
  defp flatten_union(node, acc), do: [node | acc]

  defp collapse_adjacent_literals(parts), do: collapse_adjacent_literals(parts, [])
  defp collapse_adjacent_literals([], acc), do: Enum.reverse(acc)

  defp collapse_adjacent_literals([{:literal, r} | rest], [{:literal, l} | acc_tail]) do
    collapse_adjacent_literals(rest, [{:literal, l ++ r} | acc_tail])
  end

  defp collapse_adjacent_literals([head | rest], acc) do
    collapse_adjacent_literals(rest, [head | acc])
  end

  defp group_opener?(:lparen), do: true
  defp group_opener?({:capture_start, _}), do: true
  defp group_opener?({:scoped_flags_start, _, _}), do: true
  defp group_opener?({:lookahead_start, _}), do: true
  defp group_opener?({:lookbehind_start, _}), do: true
  defp group_opener?(_), do: false

  defp operand?({:literal, _}), do: true
  defp operand?(:empty), do: true
  defp operand?(:any_character), do: true
  defp operand?(:generic_newline), do: true
  defp operand?({:meta_sequence, _}), do: true
  defp operand?({:unicode_property, _, _}), do: true
  defp operand?({:posix_class, _}), do: true
  defp operand?({:character_class, _, _}), do: true
  defp operand?({:backref, _}), do: true
  defp operand?(tok) when tok in @delimiters or tok in @boundaries, do: true
  defp operand?(_), do: false

  defp precedence(:concat), do: 2
  defp precedence(:union), do: 1

  defp to_list(c) when is_list(c), do: c
  defp to_list(c) when is_integer(c), do: [c]
end
