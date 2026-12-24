defmodule MoreStreamData.RegexGen.Tokenizer do
  @moduledoc false

  require Logger

  import Bitwise
  import MoreStreamData.RegexGen.Tokenizer.Tokens
  alias MoreStreamData.Exceptions.UnsupportedToken

  @quantifiers ~c"*+?"
  @meta_sequences ~c"wWdDsShHvV"
  @special_symbols ~c"[]{}()|.^$\\-/" ++ @quantifiers

  # Symbols that have a different value when preceded by "\"
  @escaped_symbols %{
    ?a => ?\a,
    ?0 => ?\0,
    ?t => ?\t,
    ?v => ?\v,
    ?r => ?\r,
    ?n => ?\n,
    ?f => ?\f,
    ?e => ?\e
  }

  @type range :: {:range, {char(), char()}}
  @type literal :: {:literal, char()}
  @type meta_sequence ::
          {:meta_sequence,
           :word
           | :non_word
           | :digit
           | :non_digit
           | :space
           | :non_space
           | :blank
           | :non_blank
           | :vertical_space
           | :non_vertical_space}

  @type special_quantifier :: :star | :plus | :question
  @type range_quantifier :: {non_neg_integer(), non_neg_integer() | nil}
  @type quantifier ::
          {:quantifier, special_quantifier() | range_quantifier(), :greedy | :lazy | :possessive}

  @type character_class ::
          {:character_class, :negative | :positive, [range() | literal() | meta_sequence()]}

  @type token ::
          :lparen
          | :rparen
          | :union
          | :empty
          | :any_character
          | range()
          | literal()
          | meta_sequence()
          | quantifier()
          | character_class()
          | :concat
          | :string_start
          | :string_end
          | :line_start
          | :line_end
          | {:non_token, atom()}

  @type tokenized :: [token()]

  @doc """
  Tokenizes a regular expression.
  """
  @spec tokenize(String.t()) :: tokenized()
  def tokenize(pattern) when is_binary(pattern), do: tokenize(to_codepoints(pattern), [])

  # Base case, finished parsing
  defp tokenize([], []), do: []
  defp tokenize([], acc), do: acc |> Enum.reverse() |> add_empty() |> add_concat()

  # Line and string delimiters
  defp tokenize([?\\, ?A | rest], acc), do: tokenize(rest, [:string_start | acc])
  defp tokenize([?^ | rest], acc), do: tokenize(rest, [:line_start | acc])
  defp tokenize([?$ | rest], acc), do: tokenize(rest, [:line_end | acc])
  defp tokenize([?\\, ?z | rest], acc), do: tokenize(rest, [:string_end | acc])

  # Parentheses
  # First check for unsupported cases or cases that we'll drop
  defp tokenize([?(, ??, ?= | _rest], _) do
    raise UnsupportedToken, token: <<?(, ??, ?=>>
  end

  defp tokenize([?(, ??, ?<, ?= | _rest], _) do
    raise UnsupportedToken, token: <<?(, ??, ?<, ?=>>
  end

  # Negative lookahead, ignore and pray
  defp tokenize([?(, ??, ?! | rest], acc) do
    tokenize(discard_zero_width_assertion(rest), [{:non_token, :negative_lookahead} | acc])
  end

  # Negative lookbehind, ignore and pray too
  defp tokenize([?(, ??, ?<, ?! | rest], acc) do
    tokenize(discard_zero_width_assertion(rest), [{:non_token, :negative_lookbehind} | acc])
  end

  defp tokenize([?(, ??, ?> | rest], acc) do
    Logger.warning("atomic group found, values will be generated from the first pattern option")
    tokenize(atomic_group(rest, ~c"("), acc)
  end

  # Non-capture group. Keep the paren but ignore the fact that it's non-capturing
  defp tokenize([?(, ??, ?: | rest], acc), do: tokenize(rest, [:lparen | acc])

  # Python-style named capture group (?P<name>...)
  defp tokenize([?(, ??, ?P, ?< | rest], acc) do
    tokenize(discard_named_group(rest), [:lparen | acc])
  end

  # Python-style named backreference (?P=name)
  defp tokenize([?(, ??, ?P, ?= | _rest], _) do
    raise UnsupportedToken, token: "(?P="
  end

  defp tokenize([?(, ??, ?< | rest], acc) do
    # Named capture group in the form of (?<name>...) remove everything between <>
    tokenize(discard_named_group(rest), [:lparen | acc])
  end

  # Inline comment in the form of (?# comment ). Discard it
  defp tokenize([?(, ??, ?# | rest], acc), do: tokenize(discard_comment(rest), acc)

  # Any other (?...) construct (inline modifiers like (?i), (?i:...), (?|...), (?R), etc.)
  defp tokenize([?(, ?? | rest], _) do
    raise UnsupportedToken, token: extract_unsupported_group(rest)
  end

  # PCRE verbs / newline mode settings such as (*ANYCRLF), (*UTF), etc.
  defp tokenize([?(, ?* | rest], _) do
    raise UnsupportedToken, token: extract_pcre_verb(rest)
  end

  defp tokenize([?( | rest], acc), do: tokenize(rest, [:lparen | acc])
  defp tokenize([?) | rest], acc), do: tokenize(rest, [:rparen | acc])

  # Special characters
  defp tokenize([?. | rest], acc), do: tokenize(rest, [:any_character | acc])
  defp tokenize([?| | rest], acc), do: tokenize(rest, [:union | acc])

  # Reject \1, \2, ... \9 because it's not possible to represent via NFA.
  # It still is possible to generate a regex that repeats its capturing
  # pattern but too complex. Not going to support it for now
  defp tokenize([?\\, d | _rest], _) when d in ?1..?9 do
    raise UnsupportedToken, token: <<?\\, d>>
  end

  # Same for backreference with name
  defp tokenize([?\\, group | _rest], _) when group in [?k, ?g] do
    raise UnsupportedToken, token: <<?\\, group>>
  end

  # Quantifiers
  defp tokenize([q, ?? | rest], acc) when q in @quantifiers do
    tokenize(rest, [to_quantifier(q, quantifier_mode_lazy()) | acc])
  end

  defp tokenize([q, ?+ | rest], acc) when q in @quantifiers do
    tokenize(rest, [to_quantifier(q, quantifier_mode_possessive()) | acc])
  end

  defp tokenize([q | rest], acc) when q in @quantifiers,
    do: tokenize(rest, [to_quantifier(q) | acc])

  defp tokenize([?{ | rest], acc) do
    case parse_repetition(rest) do
      nil -> tokenize(rest, [literal(?{) | acc])
      {token, remaining} -> tokenize(remaining, [token | acc])
    end
  end

  defp tokenize([?\\, seq | rest], acc) when seq in @meta_sequences do
    tokenize(rest, [to_meta_sequence(seq) | acc])
  end

  defp tokenize([?\\, ?c, char | rest], acc) when char in 0x20..0x7E do
    tokenize(rest, [{:literal, control_char(char)} | acc])
  end

  defp tokenize([?\\, ?x, ?{ | rest], acc) do
    # Consume until we hit a `}` and convert to integer
    {hex_digits, rest} = consume_hex([], rest)
    value = if(hex_digits == "", do: 0, else: String.to_integer(hex_digits, 16))
    tokenize(rest, [{:literal, value} | acc])
  end

  defp tokenize([?\\, ?x | rest], acc) do
    {value, remaining} = consume_hex_up_to_two(rest)
    tokenize(remaining, [{:literal, value} | acc])
  end

  defp tokenize([?\\, ?b | _rest], _acc) do
    raise UnsupportedToken, token: <<?\\, ?b>>
  end

  defp tokenize([?\\, ?B | _rest], _acc) do
    raise UnsupportedToken, token: <<?\\, ?B>>
  end

  defp tokenize([?\\, char | rest], acc) do
    cond do
      Map.has_key?(@escaped_symbols, char) -> @escaped_symbols[char]
      char in @special_symbols -> char
      true -> nil
    end
    |> case do
      nil -> raise UnsupportedToken, token: <<?\\, char::utf8>>
      value -> tokenize(rest, [{:literal, value} | acc])
    end
  end

  defp tokenize([?[, ?^ | rest], acc) do
    {items, remaining} = character_class(rest)
    tokenize(remaining, [{:character_class, :negative, items} | acc])
  end

  defp tokenize([?[ | rest], acc) do
    {items, remaining} = character_class(rest)
    tokenize(remaining, [{:character_class, :positive, items} | acc])
  end

  # Nothing else matched, treat as literal
  defp tokenize([char | rest], acc), do: tokenize(rest, [literal(char) | acc])

  # We can have nested groups and character classes inside; keep track of
  # nesting depth and class state until reaching the matching ')'
  defp discard_zero_width_assertion(str, rparens_left \\ 0, in_class? \\ false)

  defp discard_zero_width_assertion([?\\, _ | rest], rparens_left, in_class?) do
    discard_zero_width_assertion(rest, rparens_left, in_class?)
  end

  defp discard_zero_width_assertion([?[ | rest], rparens_left, false) do
    discard_zero_width_assertion(rest, rparens_left, true)
  end

  defp discard_zero_width_assertion([?] | rest], rparens_left, true) do
    discard_zero_width_assertion(rest, rparens_left, false)
  end

  defp discard_zero_width_assertion([_ | rest], rparens_left, true) do
    discard_zero_width_assertion(rest, rparens_left, true)
  end

  defp discard_zero_width_assertion([?( | rest], rparens_left, false) do
    discard_zero_width_assertion(rest, rparens_left + 1, false)
  end

  defp discard_zero_width_assertion([?) | rest], 0, false), do: rest

  defp discard_zero_width_assertion([?) | rest], rparens_left, false) when rparens_left > 0 do
    discard_zero_width_assertion(rest, rparens_left - 1, false)
  end

  defp discard_zero_width_assertion([_ | rest], rparens_left, false) do
    discard_zero_width_assertion(rest, rparens_left, false)
  end

  defp discard_named_group([?> | rest]), do: rest
  defp discard_named_group([_ | rest]), do: discard_named_group(rest)

  defp discard_comment([?\\, ?) | rest]), do: discard_comment(rest)
  defp discard_comment([?) | rest]), do: rest
  defp discard_comment([_ | rest]), do: discard_comment(rest)

  defp atomic_group(rest, acc, depth \\ 0, in_class? \\ false)

  defp atomic_group([?\\, c | rest], acc, depth, in_class?) do
    atomic_group(rest, [c, ?\\ | acc], depth, in_class?)
  end

  defp atomic_group([?[ | rest], acc, depth, false) do
    atomic_group(rest, [?[ | acc], depth, true)
  end

  defp atomic_group([?] | rest], acc, depth, true) do
    atomic_group(rest, [?] | acc], depth, false)
  end

  defp atomic_group([c | rest], acc, depth, true) do
    atomic_group(rest, [c | acc], depth, true)
  end

  defp atomic_group([?( | rest], acc, depth, false) do
    atomic_group(rest, [?( | acc], depth + 1, false)
  end

  defp atomic_group([?| | rest], acc, 0, false) do
    # Discard until we find the matching closing ')'. Then put the accumulated values
    # back and tokenize everything
    Enum.reverse([?) | acc]) ++ discard_rest_of_group(rest, 0, false)
  end

  # Special case when there was no "|"
  defp atomic_group([?) | rest], acc, 0, false), do: Enum.reverse([?) | acc]) ++ rest

  defp atomic_group([?) | rest], acc, depth, false) when depth > 0 do
    atomic_group(rest, [?) | acc], depth - 1, false)
  end

  defp atomic_group([c | rest], acc, depth, false) do
    atomic_group(rest, [c | acc], depth, false)
  end

  defp discard_rest_of_group([?\\, _escaped | rest], depth, in_class?) do
    discard_rest_of_group(rest, depth, in_class?)
  end

  defp discard_rest_of_group([?[ | rest], depth, false) do
    discard_rest_of_group(rest, depth, true)
  end

  defp discard_rest_of_group([?] | rest], depth, true) do
    discard_rest_of_group(rest, depth, false)
  end

  defp discard_rest_of_group([_char | rest], depth, true) do
    discard_rest_of_group(rest, depth, true)
  end

  defp discard_rest_of_group([?( | rest], depth, false) do
    discard_rest_of_group(rest, depth + 1, false)
  end

  defp discard_rest_of_group([?) | rest], 0, false), do: rest

  defp discard_rest_of_group([?) | rest], depth, false) when depth > 0 do
    discard_rest_of_group(rest, depth - 1, false)
  end

  defp discard_rest_of_group([_char | rest], depth, false) do
    discard_rest_of_group(rest, depth, false)
  end

  # When inside character class "[]" everything is considered as literal except
  # for ranges like [a-z] and character classes like \w
  @spec character_class(charlist()) :: {[token()], charlist()}
  defp character_class(pattern), do: character_class(pattern, [])
  defp character_class([?] | rest], items), do: {Enum.reverse(items), rest}

  defp character_class([?\\, ?- | rest], items) do
    character_class(rest, [{:literal, ?-} | items])
  end

  defp character_class([?\\, ?c, char | rest], items) when char in 0x20..0x7E do
    character_class(rest, [{:literal, control_char(char)} | items])
  end

  defp character_class([char1, ?-, ?] | rest], items) do
    {Enum.reverse([{:literal, ?-}, {:literal, char1} | items]), rest}
  end

  defp character_class([low, ?-, high | rest], items) when low <= high do
    character_class(rest, [{:range, {low, high}} | items])
  end

  defp character_class([low, ?-, high | _] = _pattern, _items) when low > high do
    raise UnsupportedToken, token: <<low::utf8, ?-, high::utf8>>
  end

  defp character_class([?\\, s | rest], items) when s in @meta_sequences do
    character_class(rest, [to_meta_sequence(s) | items])
  end

  defp character_class([?\\, s | rest], items) when s in @special_symbols do
    character_class(rest, [literal(s) | items])
  end

  defp character_class([?\\, s | rest], items) do
    character_class(rest, [literal(Map.get(@escaped_symbols, s, s)) | items])
  end

  defp character_class([char | rest], items) do
    character_class(rest, [literal(char) | items])
  end

  @spec to_quantifier(char(), :greedy | :lazy | :possessive) :: quantifier()
  defp to_quantifier(char, mode \\ :greedy)
  defp to_quantifier(?*, mode), do: quantifier(:star, mode)
  defp to_quantifier(?+, mode), do: quantifier(:plus, mode)
  defp to_quantifier(??, mode), do: quantifier(:question, mode)

  @spec to_meta_sequence(char()) :: meta_sequence()
  defp to_meta_sequence(?w), do: {:meta_sequence, :word}
  defp to_meta_sequence(?W), do: {:meta_sequence, :non_word}
  defp to_meta_sequence(?d), do: {:meta_sequence, :digit}
  defp to_meta_sequence(?D), do: {:meta_sequence, :non_digit}
  defp to_meta_sequence(?s), do: {:meta_sequence, :space}
  defp to_meta_sequence(?S), do: {:meta_sequence, :non_space}
  defp to_meta_sequence(?h), do: {:meta_sequence, :blank}
  defp to_meta_sequence(?H), do: {:meta_sequence, :non_blank}
  defp to_meta_sequence(?v), do: {:meta_sequence, :vertical_space}
  defp to_meta_sequence(?V), do: {:meta_sequence, :non_vertical_space}

  defp parse_repetition(chars) do
    {low_digits, rest} = take_digits(chars, [])

    case rest do
      [?} | after_brace] when low_digits != [] ->
        exact = List.to_integer(low_digits)
        {mode, remaining} = parse_quantifier_mode(after_brace)
        {quantifier(exact, exact, mode), remaining}

      [?, | after_comma] ->
        {high_digits, rest2} = take_digits(after_comma, [])
        build_range_repetition(low_digits, high_digits, rest2)

      _ ->
        nil
    end
  end

  defp build_range_repetition([], [], _rest), do: nil

  defp build_range_repetition([], high_digits, [?} | after_brace]) do
    high = List.to_integer(high_digits)
    {mode, remaining} = parse_quantifier_mode(after_brace)
    {quantifier(0, high, mode), remaining}
  end

  defp build_range_repetition(low_digits, [], [?} | after_brace]) do
    low = List.to_integer(low_digits)
    {mode, remaining} = parse_quantifier_mode(after_brace)
    {quantifier(low, nil, mode), remaining}
  end

  defp build_range_repetition(low_digits, high_digits, [?} | after_brace]) do
    low = List.to_integer(low_digits)
    high = List.to_integer(high_digits)

    if low <= high do
      {mode, remaining} = parse_quantifier_mode(after_brace)
      {quantifier(low, high, mode), remaining}
    else
      nil
    end
  end

  defp build_range_repetition(_, _, _), do: nil

  defp take_digits([d | rest], acc) when d in ?0..?9, do: take_digits(rest, [d | acc])
  defp take_digits(rest, acc), do: {Enum.reverse(acc), rest}

  defp parse_quantifier_mode([?? | rest]), do: {quantifier_mode_lazy(), rest}
  defp parse_quantifier_mode([?+ | rest]), do: {quantifier_mode_possessive(), rest}
  defp parse_quantifier_mode(rest), do: {quantifier_mode_greedy(), rest}

  defp add_empty([:union | _] = tokens), do: add_empty(tokens, [:empty])
  defp add_empty(tokens), do: add_empty(tokens, [])

  defp add_empty([], acc), do: Enum.reverse(acc)

  defp add_empty([:lparen, :rparen | rest], acc) do
    add_empty(rest, [:rparen, :empty, :lparen | acc])
  end

  defp add_empty([prec, :union | rest], acc)
       when prec in [:lparen, :line_start, :string_start, :union] do
    add_empty([:union | rest], [:empty, prec | acc])
  end

  defp add_empty([:union], acc) do
    Enum.reverse([:empty, :union | acc])
  end

  defp add_empty([:union, suc | rest], acc) when suc in [:rparen, :line_end, :string_end] do
    add_empty([suc | rest], [:empty, :union | acc])
  end

  defp add_empty([head | rest], acc), do: add_empty(rest, [head | acc])

  defp add_concat(tokenized), do: add_concat(tokenized, [])
  defp add_concat([], acc), do: Enum.reverse(acc)
  defp add_concat([elem], acc), do: Enum.reverse([elem | acc])

  defp add_concat([head | rest], acc) do
    next_real = Enum.find(rest, fn token -> not non_token?(token) end)

    if can_end?(head) and not is_nil(next_real) and can_start?(next_real) do
      add_concat(rest, [:concat, head | acc])
    else
      add_concat(rest, [head | acc])
    end
  end

  defp non_token?({:non_token, _}), do: true
  defp non_token?(_), do: false

  defp can_end?(:rparen), do: true
  defp can_end?(:empty), do: true
  defp can_end?({:literal, _}), do: true
  defp can_end?({:meta_sequence, _}), do: true
  defp can_end?({:character_class, _, _}), do: true
  defp can_end?(:any_character), do: true
  defp can_end?({:quantifier, _, _}), do: true
  defp can_end?(:line_start), do: true
  defp can_end?(:string_start), do: true
  defp can_end?(_), do: false

  defp can_start?(:lparen), do: true
  defp can_start?(:empty), do: true
  defp can_start?({:literal, _}), do: true
  defp can_start?({:meta_sequence, _}), do: true
  defp can_start?({:character_class, _, _}), do: true
  defp can_start?(:any_character), do: true
  defp can_start?(:line_end), do: true
  defp can_start?(:string_end), do: true
  defp can_start?(_), do: false

  defp control_char(char) when char in ?a..?z, do: bxor(char - 32, 0x40)
  defp control_char(char), do: bxor(char, 0x40)

  defp hex_digit?(d), do: d in ?0..?9 or d in ?a..?f or d in ?A..?F

  defp consume_hex_up_to_two([d1, d2 | rest]) do
    cond do
      hex_digit?(d1) and hex_digit?(d2) -> {String.to_integer(<<d1, d2>>, 16), rest}
      hex_digit?(d1) -> {String.to_integer(<<d1>>, 16), [d2 | rest]}
      true -> {0, [d1, d2 | rest]}
    end
  end

  defp consume_hex_up_to_two([d1 | rest]) do
    if hex_digit?(d1), do: {String.to_integer(<<d1>>, 16), rest}, else: {0, [d1 | rest]}
  end

  defp consume_hex_up_to_two([]), do: {0, []}

  defp extract_pcre_verb(chars) do
    verb = Enum.take_while(chars, &(&1 != ?)))
    "(*#{List.to_string(verb)})"
  end

  defp extract_unsupported_group(chars) do
    prefix = Enum.take_while(chars, &(&1 not in [?), ?:]))
    "(?#{List.to_string(prefix)}"
  end

  defp consume_hex(acc, [?} | rest]), do: {Enum.reverse(acc) |> to_string(), rest}
  defp consume_hex(acc, [d | rest]), do: consume_hex([d | acc], rest)

  defp to_codepoints(str) when is_binary(str) do
    for <<c::utf8 <- str>>, do: c
  end
end
