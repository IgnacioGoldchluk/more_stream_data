defmodule MoreStreamData.RegexGen.Strategy do
  @moduledoc false

  require Logger

  alias MoreStreamData.RegexGen.{AST, Tokenizer}

  alias MoreStreamData.RegexGen.Tokenizer.{Metadata, Tokens}

  @word Enum.concat([Enum.to_list(?a..?z), Enum.to_list(?A..?Z), Enum.to_list(?0..?9), [?_]])
  @non_word 32..255
            |> Enum.filter(fn char ->
              String.printable?(<<char>>) and not Enum.member?(@word, char)
            end)

  @extended_ascii Enum.to_list(0..255)
  @extended_ascii_printable Enum.filter(@extended_ascii, &String.printable?(<<&1>>))

  @digits Enum.to_list(?0..?9)
  @blanks [?\s, ?\t]
  @whitespace ~c"\r\n\t\v\f\s"
  @verticals [?\n, ?\v, ?\r, ?\f]
  @newlines [?\n]

  @non_digit_all @extended_ascii -- @digits
  @non_digit_printable @extended_ascii_printable -- @digits
  @non_space_all @extended_ascii -- @whitespace
  @non_space_printable @extended_ascii_printable -- @whitespace
  @non_blank_all @extended_ascii -- @blanks
  @non_blank_printable @extended_ascii_printable -- @blanks
  @non_vertical_all @extended_ascii -- @verticals
  @non_vertical_printable @extended_ascii_printable -- @verticals
  @non_newline_all @extended_ascii -- @newlines
  @non_newline_printable @extended_ascii_printable -- @newlines

  @digit_set MapSet.new(@digits)
  @space_set MapSet.new(@whitespace)
  @vertical_set MapSet.new(@verticals)
  @word_set MapSet.new(@word)
  @blank_set MapSet.new(@blanks)
  @all_ascii_set MapSet.new(0..127)
  @printable_ascii_set MapSet.new(@extended_ascii_printable)

  @doc """
  Generates values for the given regex
  """
  @spec from_regex(String.t() | Regex.t(), Keyword.t()) :: StreamData.t(String.t())
  def from_regex(regex, opts) when is_struct(regex, Regex) do
    case opts[:max_length] do
      nil -> :ok
      n when is_integer(n) and n > 0 -> :ok
      invalid -> raise ArgumentError, "max_length must be a positive integer, got: #{invalid}"
    end

    character_set = Keyword.get(opts, :character_set, :all)

    unless character_set in [:all, :printable] do
      raise ArgumentError,
            "character_set must be :all or :printable, got: #{inspect(character_set)}"
    end

    options = parse_opts(regex, opts)

    if :unicode in options[:regex_opts] do
      Logger.warning(
        "unicode modifier (/u) is not supported yet; falling back to ASCII generation"
      )
    end

    source = Regex.source(regex)
    pattern = if(:extended in options[:regex_opts], do: remove_extended(source), else: source)

    tokens = Tokenizer.tokenize(pattern)
    {non_tokens, tokens} = split_tokens(tokens)

    ast = AST.parse(tokens)
    max_length = opts[:max_length]
    validate_max_length!(ast, max_length)

    ast
    |> from_ast(options, max_length)
    |> StreamData.map(&to_string_and_metadata(&1, options))
    |> apply_anchors(options)
    |> filter_if_zero_width_assertions(non_tokens, regex)
    |> filter_length(max_length)
  end

  def from_regex(regex, opts) when is_binary(regex), do: from_regex(Regex.compile!(regex), opts)

  defp validate_max_length!(_ast, nil), do: :ok

  defp validate_max_length!(ast, max_length) do
    min_len = min_length(ast)

    if min_len > max_length do
      raise ArgumentError,
            "max_length=#{max_length} but regex requires at least #{min_len} characters"
    end

    :ok
  end

  defp parse_opts(regex, opts) do
    [character_set: :all] |> Keyword.merge(opts) |> Keyword.put(:regex_opts, Regex.opts(regex))
  end

  defp from_ast(:empty, _opts, _budget), do: StreamData.constant([])

  defp from_ast({:literal, value}, opts, _budget) do
    if :caseless in opts[:regex_opts] do
      caseless_literal(value)
    else
      StreamData.constant(value)
    end
  end

  defp from_ast({:union, branches}, opts, nil) do
    branches |> Enum.map(&from_ast(&1, opts, nil)) |> StreamData.one_of()
  end

  defp from_ast({:union, branches}, opts, budget) do
    branches
    |> Enum.filter(&(min_length(&1) <= budget))
    |> Enum.map(&from_ast(&1, opts, budget))
    |> StreamData.one_of()
  end

  defp from_ast({:concat, parts}, opts, nil) do
    parts |> Enum.map(&from_ast(&1, opts, nil)) |> StreamData.fixed_list()
  end

  defp from_ast({:concat, parts}, opts, budget) do
    case fixed_length({:concat, parts}) do
      {:fixed, _} ->
        parts |> Enum.map(&from_ast(&1, opts, nil)) |> StreamData.fixed_list()

      :variable ->
        parts
        |> pair_with_suffix_mins()
        |> concat_with_budget(opts, budget, [])
    end
  end

  # We still have to pass the modifiers to know what values to generate.
  # '/u' -> use :printable from StreamData instead of ascii
  defp from_ast({:meta_sequence, :word}, _, _), do: StreamData.member_of(@word)
  defp from_ast({:meta_sequence, :digit}, _, _), do: StreamData.integer(?0..?9)
  defp from_ast({:meta_sequence, :blank}, _, _), do: StreamData.member_of(@blanks)
  defp from_ast({:meta_sequence, :space}, _, _), do: StreamData.member_of(@whitespace)
  defp from_ast({:meta_sequence, :non_word}, _, _), do: StreamData.member_of(@non_word)
  defp from_ast({:meta_sequence, :vertical_space}, _, _), do: StreamData.member_of(@verticals)

  defp from_ast({:meta_sequence, :non_vertical_space}, opts, _) do
    StreamData.member_of(non_vertical_chars(opts[:character_set]))
  end

  defp from_ast({:meta_sequence, :non_digit}, opts, _) do
    StreamData.member_of(non_digit_chars(opts[:character_set]))
  end

  defp from_ast({:meta_sequence, :non_blank}, opts, _) do
    StreamData.member_of(non_blank_chars(opts[:character_set]))
  end

  defp from_ast({:meta_sequence, :non_space}, opts, _) do
    StreamData.member_of(non_space_chars(opts[:character_set]))
  end

  defp from_ast(:any_character, opts, _) do
    if :dotall in opts[:regex_opts] do
      ascii_codepoint(opts[:character_set])
    else
      StreamData.member_of(non_newline_chars(opts[:character_set]))
    end
  end

  defp from_ast({:range, {low, high}}, opts, _) do
    if :caseless in opts[:regex_opts] do
      caseless_range(low, high)
    else
      StreamData.integer(low..high)
    end
  end

  defp from_ast({:character_class, :positive, set}, opts, _) do
    gens =
      Enum.flat_map(set, fn
        {:character_class, :negative, inner_set} ->
          allowed = negative_class_allowed(inner_set, opts)

          if MapSet.size(allowed) == 0 do
            []
          else
            [allowed |> Enum.sort() |> StreamData.member_of()]
          end

        item ->
          [from_ast(item, opts, nil)]
      end)

    case gens do
      [] -> raise ArgumentError, "negative character class matches no characters"
      [single] -> single
      many -> StreamData.one_of(many)
    end
  end

  defp from_ast({:character_class, :negative, set}, opts, _) do
    allowed = negative_class_allowed(set, opts)

    if MapSet.size(allowed) == 0 do
      raise ArgumentError, "negative character class matches no characters"
    end

    allowed |> Enum.sort() |> StreamData.member_of()
  end

  defp from_ast({:quantifier, quantifier, _greedy_lazy, expression}, opts, nil) do
    StreamData.list_of(from_ast(expression, opts, nil), list_opts(quantifier))
  end

  defp from_ast({:quantifier, quantifier, _greedy_lazy, expression}, opts, budget) do
    {q_min, q_max} = quantifier_bounds(quantifier)
    expr_min = min_length(expression)
    max_by_budget = if(expr_min > 0, do: div(budget, expr_min), else: max(q_min, budget))
    effective_max = if(is_nil(q_max), do: max_by_budget, else: min(q_max, max_by_budget))

    case fixed_length(expression) do
      {:fixed, _} ->
        StreamData.list_of(
          from_ast(expression, opts, nil),
          min_length: q_min,
          max_length: effective_max
        )

      :variable ->
        StreamData.integer(q_min..effective_max)
        |> StreamData.bind(fn reps ->
          repeat_with_budget(expression, reps, expr_min, opts, budget, [])
        end)
    end
  end

  # Workaround for line/string delimiters
  defp from_ast(delimiter, _, _)
       when delimiter in [:line_start, :line_end, :string_start, :string_end] do
    StreamData.constant(delimiter)
  end

  defp negative_class_allowed(set, opts) do
    base = all_values(opts[:character_set])
    caseless? = :caseless in opts[:regex_opts]
    excluded = all_values(set, base, caseless?)
    MapSet.difference(base, excluded)
  end

  defp list_opts(:star), do: []
  defp list_opts(:plus), do: [min_length: 1]
  defp list_opts(:question), do: [max_length: 1]
  defp list_opts({m, m}), do: [length: m]

  defp list_opts({m, n}) do
    Keyword.reject([min_length: m, max_length: n], fn {_k, v} -> is_nil(v) end)
  end

  defp quantifier_bounds(:star), do: {0, nil}
  defp quantifier_bounds(:plus), do: {1, nil}
  defp quantifier_bounds(:question), do: {0, 1}
  defp quantifier_bounds({m, n}), do: {m, n}

  defp pair_with_suffix_mins(parts) do
    {paired, _total} =
      parts
      |> Enum.reverse()
      |> Enum.map_reduce(0, fn part, acc ->
        {{part, acc}, acc + min_length(part)}
      end)

    Enum.reverse(paired)
  end

  defp concat_with_budget([], _opts, _budget, acc) do
    StreamData.constant(Enum.reverse(acc))
  end

  defp concat_with_budget([{part, rest_min} | tail], opts, budget, acc) do
    part_budget = max(0, budget - rest_min)

    StreamData.bind(from_ast(part, opts, part_budget), fn val ->
      used = generated_length(val)
      concat_with_budget(tail, opts, max(0, budget - used), [val | acc])
    end)
  end

  defp repeat_with_budget(_expr, 0, _expr_min, _opts, _budget, acc) do
    StreamData.constant(Enum.reverse(acc))
  end

  defp repeat_with_budget(expr, reps, expr_min, opts, budget, acc) do
    item_budget = max(0, budget - (reps - 1) * expr_min)

    StreamData.bind(from_ast(expr, opts, item_budget), fn val ->
      used = generated_length(val)
      repeat_with_budget(expr, reps - 1, expr_min, opts, max(0, budget - used), [val | acc])
    end)
  end

  defp min_length(:empty), do: 0
  defp min_length(d) when d in [:line_start, :line_end, :string_start, :string_end], do: 0
  defp min_length({:literal, chars}) when is_list(chars), do: length(chars)
  defp min_length({:literal, _char}), do: 1
  defp min_length(:any_character), do: 1
  defp min_length({:meta_sequence, _}), do: 1
  defp min_length({:character_class, _, _}), do: 1
  defp min_length({:range, _}), do: 1
  defp min_length({:concat, parts}), do: Enum.reduce(parts, 0, &(min_length(&1) + &2))
  defp min_length({:union, branches}), do: branches |> Enum.map(&min_length/1) |> Enum.min()
  defp min_length({:quantifier, :star, _, _}), do: 0
  defp min_length({:quantifier, :question, _, _}), do: 0
  defp min_length({:quantifier, :plus, _, expr}), do: min_length(expr)
  defp min_length({:quantifier, {m, _n}, _, expr}), do: m * min_length(expr)

  defp fixed_length(:empty), do: {:fixed, 0}

  defp fixed_length(d) when d in [:line_start, :line_end, :string_start, :string_end],
    do: {:fixed, 0}

  defp fixed_length({:literal, chars}) when is_list(chars), do: {:fixed, length(chars)}
  defp fixed_length({:literal, _char}), do: {:fixed, 1}
  defp fixed_length(:any_character), do: {:fixed, 1}
  defp fixed_length({:meta_sequence, _}), do: {:fixed, 1}
  defp fixed_length({:character_class, _, _}), do: {:fixed, 1}
  defp fixed_length({:range, _}), do: {:fixed, 1}

  defp fixed_length({:concat, parts}) do
    Enum.reduce_while(parts, {:fixed, 0}, fn part, {:fixed, acc} ->
      case fixed_length(part) do
        {:fixed, n} -> {:cont, {:fixed, acc + n}}
        :variable -> {:halt, :variable}
      end
    end)
  end

  defp fixed_length({:quantifier, {m, m}, _, expr}) do
    case fixed_length(expr) do
      {:fixed, n} -> {:fixed, m * n}
      :variable -> :variable
    end
  end

  defp fixed_length(_), do: :variable

  defp generated_length(val) when is_integer(val), do: 1
  defp generated_length(val) when is_atom(val), do: 0
  defp generated_length(l) when is_list(l), do: Enum.reduce(l, 0, &(generated_length(&1) + &2))

  defp non_digit_chars(:all), do: @non_digit_all
  defp non_digit_chars(:printable), do: @non_digit_printable

  defp non_space_chars(:all), do: @non_space_all
  defp non_space_chars(:printable), do: @non_space_printable

  defp non_blank_chars(:all), do: @non_blank_all
  defp non_blank_chars(:printable), do: @non_blank_printable

  defp non_vertical_chars(:all), do: @non_vertical_all
  defp non_vertical_chars(:printable), do: @non_vertical_printable

  defp non_newline_chars(:all), do: @non_newline_all
  defp non_newline_chars(:printable), do: @non_newline_printable

  defp all_values(classes, base, caseless?) when is_list(classes) do
    classes |> Enum.map(&all_values(&1, base, caseless?)) |> Enum.reduce(&MapSet.union/2)
  end

  defp all_values({:meta_sequence, :digit}, _base, _caseless?), do: @digit_set

  defp all_values({:meta_sequence, :non_digit}, base, _caseless?),
    do: not_values(@digit_set, base)

  defp all_values({:meta_sequence, :space}, _base, _caseless?), do: @space_set

  defp all_values({:meta_sequence, :non_space}, base, _caseless?),
    do: not_values(@space_set, base)

  defp all_values({:meta_sequence, :word}, _base, _caseless?), do: @word_set
  defp all_values({:meta_sequence, :non_word}, base, _caseless?), do: not_values(@word_set, base)
  defp all_values({:meta_sequence, :blank}, _base, _caseless?), do: @blank_set

  defp all_values({:meta_sequence, :non_blank}, base, _caseless?),
    do: not_values(@blank_set, base)

  defp all_values({:meta_sequence, :vertical_space}, _base, _caseless?), do: @vertical_set

  defp all_values({:meta_sequence, :non_vertical_space}, base, _caseless?),
    do: not_values(@vertical_set, base)

  defp all_values({:character_class, :negative, set}, base, caseless?),
    do: not_values(all_values(set, base, caseless?), base)

  defp all_values({:range, {low, high}}, _base, true),
    do: low..high |> MapSet.new() |> expand_caseless()

  defp all_values({:range, {low, high}}, _base, false), do: MapSet.new(low..high)
  defp all_values({:literal, val}, _base, true), do: [val] |> MapSet.new() |> expand_caseless()
  defp all_values({:literal, val}, _base, false), do: MapSet.new([val])
  defp all_values(:printable), do: @printable_ascii_set
  defp all_values(:all), do: @all_ascii_set

  @spec not_values(MapSet.t(), MapSet.t()) :: MapSet.t()
  defp not_values(other, base), do: MapSet.difference(base, other)

  defp expand_caseless(set) do
    Enum.reduce(set, set, fn
      c, acc when c in ?a..?z -> MapSet.put(acc, c - 32)
      c, acc when c in ?A..?Z -> MapSet.put(acc, c + 32)
      _c, acc -> acc
    end)
  end

  defp ascii_letter?(c), do: c in ?a..?z or c in ?A..?Z

  defp caseless_char(c) when c in ?a..?z, do: StreamData.member_of([c, c - 32])
  defp caseless_char(c) when c in ?A..?Z, do: StreamData.member_of([c, c + 32])
  defp caseless_char(c), do: StreamData.constant(c)

  defp caseless_literal(char) when is_integer(char), do: caseless_char(char)

  defp caseless_literal(chars) when is_list(chars) do
    if Enum.any?(chars, &ascii_letter?/1) do
      chars |> Enum.map(&caseless_char/1) |> StreamData.fixed_list()
    else
      StreamData.constant(chars)
    end
  end

  defp caseless_range(low, high) do
    upper_extra = shifted_overlap_outside({low, high}, {?a, ?z}, -32)
    lower_extra = shifted_overlap_outside({low, high}, {?A, ?Z}, 32)

    case [{low, high} | upper_extra ++ lower_extra] do
      [{lo, hi}] ->
        StreamData.integer(lo..hi)

      ranges ->
        ranges
        |> Enum.map(fn {lo, hi} -> {hi - lo + 1, StreamData.integer(lo..hi)} end)
        |> StreamData.frequency()
    end
  end

  defp shifted_overlap_outside({low, high}, {ref_lo, ref_hi}, delta) do
    lo = max(low, ref_lo)
    hi = min(high, ref_hi)

    if lo <= hi do
      subtract_range({lo + delta, hi + delta}, {low, high})
    else
      []
    end
  end

  defp subtract_range({a1, a2}, {b1, b2}) do
    cond do
      b2 < a1 or b1 > a2 -> [{a1, a2}]
      b1 <= a1 and b2 >= a2 -> []
      b1 <= a1 -> [{b2 + 1, a2}]
      b2 >= a2 -> [{a1, b1 - 1}]
      true -> [{a1, b1 - 1}, {b2 + 1, a2}]
    end
  end

  # Modifiers and metadata

  defp apply_anchors(regex_metadata_gen, opts) do
    if is_nil(opts[:max_length]) do
      StreamData.bind(regex_metadata_gen, fn {regex_gen, metadata} ->
        StreamData.tuple({to_prepend(metadata, opts), to_append(metadata, opts)})
        |> StreamData.map(fn {prefix, suffix} -> Enum.join([prefix, regex_gen, suffix]) end)
      end)
    else
      StreamData.bind(regex_metadata_gen, fn {string, metadata} ->
        left_to_gen = max(0, opts[:max_length] - String.length(string))

        if left_to_gen == 0 do
          StreamData.constant(string)
        else
          StreamData.integer(0..left_to_gen)
          |> StreamData.bind(fn chars_to_prepend ->
            chars_to_append = max(0, left_to_gen - chars_to_prepend)

            StreamData.tuple({
              to_prepend_bounded(metadata, opts, chars_to_prepend),
              to_append_bounded(metadata, opts, chars_to_append)
            })
            |> StreamData.map(fn {prefix, suffix} -> prefix <> string <> suffix end)
          end)
        end
      end)
    end
  end

  # Prepend cases
  # anchor_start?: true -> can't add anything
  # line_start?: true -> can add lines
  # both false -> can add anything
  defp to_prepend(%Metadata{anchor_start?: true}, _), do: StreamData.constant("")

  defp to_prepend(%Metadata{line_start?: true}, opts) do
    StreamData.list_of(ascii_string(opts[:character_set]))
    |> StreamData.map(fn
      [] -> ""
      lines -> Enum.join(lines, "\n") <> "\n"
    end)
  end

  defp to_prepend(%Metadata{}, opts), do: ascii_string(opts[:character_set])

  defp to_prepend_bounded(%Metadata{anchor_start?: true}, _opts, _max),
    do: StreamData.constant("")

  defp to_prepend_bounded(_metadata, _opts, 0), do: StreamData.constant("")

  defp to_prepend_bounded(%Metadata{line_start?: true}, opts, max) do
    StreamData.one_of([
      StreamData.constant(""),
      ascii_string(opts[:character_set], max_length: max - 1) |> StreamData.map(&(&1 <> "\n"))
    ])
  end

  defp to_prepend_bounded(%Metadata{}, opts, max),
    do: ascii_string(opts[:character_set], max_length: max)

  # Same case as prepend
  defp to_append(%Metadata{anchor_end?: true}, _), do: StreamData.constant("")

  defp to_append(%Metadata{line_end?: true}, opts) do
    StreamData.list_of(ascii_string(opts[:character_set]))
    |> StreamData.map(fn
      [] -> ""
      lines -> "\n" <> Enum.join(lines, "\n")
    end)
  end

  defp to_append(%Metadata{}, opts), do: ascii_string(opts[:character_set])

  defp to_append_bounded(%Metadata{anchor_end?: true}, _opts, _max), do: StreamData.constant("")
  defp to_append_bounded(_metadata, _opts, 0), do: StreamData.constant("")

  defp to_append_bounded(%Metadata{line_end?: true}, opts, max) do
    StreamData.one_of([
      StreamData.constant(""),
      ascii_string(opts[:character_set], max_length: max - 1) |> StreamData.map(&("\n" <> &1))
    ])
  end

  defp to_append_bounded(%Metadata{}, opts, max),
    do: ascii_string(opts[:character_set], max_length: max)

  def remove_extended(pattern) when is_binary(pattern) do
    pattern |> strip_ext(:normal, []) |> IO.iodata_to_binary()
  end

  defp strip_ext(<<>>, _state, acc), do: Enum.reverse(acc)

  # Inline comment (?#...) — keep verbatim until closing ')'
  defp strip_ext(<<?), rest::binary>>, :inline_comment, acc) do
    strip_ext(rest, :normal, [?) | acc])
  end

  defp strip_ext(<<chr, rest::binary>>, :inline_comment, acc) do
    strip_ext(rest, :inline_comment, [chr | acc])
  end

  # Line comment #...\n — discard until newline
  defp strip_ext(<<?\n, rest::binary>>, :comment, acc), do: strip_ext(rest, :normal, acc)
  defp strip_ext(<<_, rest::binary>>, :comment, acc), do: strip_ext(rest, :comment, acc)

  # Quoted literal \Q...\E — keep everything verbatim until \E.
  # If a character is emitted while in {:quoted, :class_start}, upgrade return state to :class
  # so that only an empty \Q\E preserves leading ']' semantics.
  defp strip_ext(<<?\\, ?E, rest::binary>>, {:quoted, return_state}, acc) do
    strip_ext(rest, return_state, [?E, ?\\ | acc])
  end

  defp strip_ext(<<chr, rest::binary>>, {:quoted, :class_start}, acc) do
    strip_ext(rest, {:quoted, :class}, [chr | acc])
  end

  defp strip_ext(<<chr, rest::binary>>, {:quoted, return_state}, acc) do
    strip_ext(rest, {:quoted, return_state}, [chr | acc])
  end

  # Inside character class [...] — keep everything verbatim (including #, \n, whitespace)
  # Handle \Q...\E, stray \E, leading ']', POSIX classes [:...:], and escaped characters like \] and \\
  defp strip_ext(<<?\\, ?Q, rest::binary>>, state, acc) when state in [:class_start, :class] do
    strip_ext(rest, {:quoted, state}, [?Q, ?\\ | acc])
  end

  defp strip_ext(<<?\\, ?E, rest::binary>>, :class_start, acc) do
    strip_ext(rest, :class_start, [?E, ?\\ | acc])
  end

  defp strip_ext(<<?\\, chr, rest::binary>>, state, acc) when state in [:class_start, :class] do
    strip_ext(rest, :class, [chr, ?\\ | acc])
  end

  defp strip_ext(<<?[, ?:, rest::binary>>, state, acc) when state in [:class_start, :class] do
    case consume_ext_posix(rest, [?:, ?[]) do
      {:ok, posix_acc, remaining} -> strip_ext(remaining, :class, posix_acc ++ acc)
      :error -> strip_ext(rest, :class, [?:, ?[ | acc])
    end
  end

  defp strip_ext(<<?], rest::binary>>, :class_start, acc) do
    strip_ext(rest, :class, [?] | acc])
  end

  defp strip_ext(<<?], rest::binary>>, :class, acc) do
    strip_ext(rest, :normal, [?] | acc])
  end

  defp strip_ext(<<chr, rest::binary>>, state, acc) when state in [:class_start, :class] do
    strip_ext(rest, :class, [chr | acc])
  end

  # Normal state
  defp strip_ext(<<?\\, ?Q, rest::binary>>, :normal, acc) do
    strip_ext(rest, {:quoted, :normal}, [?Q, ?\\ | acc])
  end

  # '#' can be added directly since it has no special meaning outside /x mode
  defp strip_ext(<<?\\, ?#, rest::binary>>, :normal, acc) do
    strip_ext(rest, :normal, [?# | acc])
  end

  # Escaped whitespace in /x mode is a literal whitespace character
  defp strip_ext(<<?\\, ws, rest::binary>>, :normal, acc) when ws in @whitespace do
    strip_ext(rest, :normal, [ws | acc])
  end

  # Preserve any other escaped character (including \\, \[, \], \d, etc.)
  defp strip_ext(<<?\\, chr, rest::binary>>, :normal, acc) do
    strip_ext(rest, :normal, [chr, ?\\ | acc])
  end

  # Special case for (?#...), will be deleted later by the tokenizer
  defp strip_ext("(?#" <> rest, :normal, acc) do
    strip_ext(rest, :inline_comment, ["(?#" | acc])
  end

  # Enter character class in :class_start state (leading ']' or empty \Q\E before ']' stays inside)
  defp strip_ext("[^" <> rest, :normal, acc) do
    strip_ext(rest, :class_start, ["[^" | acc])
  end

  defp strip_ext(<<?[, rest::binary>>, :normal, acc) do
    strip_ext(rest, :class_start, [?[ | acc])
  end

  # Comment, ignore until newline
  defp strip_ext(<<?#, rest::binary>>, :normal, acc) do
    strip_ext(rest, :comment, acc)
  end

  # Whitespace outside of class, delete
  defp strip_ext(<<char, rest::binary>>, :normal, acc) when char in @whitespace do
    strip_ext(rest, :normal, acc)
  end

  # Anything else is kept
  defp strip_ext(<<chr, rest::binary>>, :normal, acc), do: strip_ext(rest, :normal, [chr | acc])

  defp consume_ext_posix(<<?^, rest::binary>>, acc),
    do: consume_ext_posix_name(rest, [?^ | acc], 0)

  defp consume_ext_posix(rest, acc), do: consume_ext_posix_name(rest, acc, 0)

  defp consume_ext_posix_name(<<?:, ?], rest::binary>>, acc, len) when len > 0 do
    {:ok, [?], ?: | acc], rest}
  end

  defp consume_ext_posix_name(<<c, rest::binary>>, acc, len) when c in ?a..?z do
    consume_ext_posix_name(rest, [c | acc], len + 1)
  end

  defp consume_ext_posix_name(_rest, _acc, _len), do: :error

  defp ascii_string(charset, opts \\ [])
  defp ascii_string(:all, opts), do: StreamData.string(@extended_ascii, opts)
  defp ascii_string(:printable, opts), do: StreamData.string(@extended_ascii_printable, opts)

  defp ascii_codepoint(:all), do: StreamData.integer(0..255)
  defp ascii_codepoint(:printable), do: StreamData.member_of(@extended_ascii_printable)

  defp to_list(c) when is_list(c), do: c
  defp to_list(c) when is_integer(c) or is_atom(c), do: [c]

  defp to_string_and_metadata(output, options) do
    flat = output |> to_list() |> List.flatten()
    # Extract all delimiters from the beginning and end of string
    {starts, no_start} = Enum.split_while(flat, &(&1 in Tokens.delimiters()))
    {ends, no_end} = no_start |> Enum.reverse() |> Enum.split_while(&(&1 in Tokens.delimiters()))
    codepoints = Enum.reverse(no_end)

    {to_string(codepoints), Metadata.new(starts ++ ends, options[:regex_opts])}
  end

  defp split_tokens(tokens) when is_list(tokens) do
    {non_tokens, tokens} = Enum.split_with(tokens, &match?({:non_token, _}, &1))
    {Enum.map(non_tokens, fn {:non_token, val} -> val end), tokens}
  end

  defp filter_if_zero_width_assertions(gen, non_tokens, regex) do
    # We cannot generate from here based on zero width assertions because
    # the algorithm generates per token, it cannot look ahead or behind and
    # perform a conditional filtering. So instead what we do is, if the regex
    # contains a lookaround, we generate the regex normally, and then do a
    # match filter, because it is expected that the supported zero width assertions
    # are very unlikely to throw non-matching regexes
    supported_zwa = [:negative_lookahead, :negative_lookbehind]

    if Enum.any?(supported_zwa, &(&1 in non_tokens)) do
      StreamData.filter(gen, fn str -> Regex.match?(regex, str) end)
    else
      gen
    end
  end

  defp filter_length(gen, nil), do: gen

  defp filter_length(gen, max_length) do
    StreamData.filter(gen, fn string -> String.length(string) <= max_length end)
  end
end
