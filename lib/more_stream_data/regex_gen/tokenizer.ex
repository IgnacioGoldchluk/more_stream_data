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
    ?t => ?\t,
    ?v => ?\v,
    ?r => ?\r,
    ?n => ?\n,
    ?f => ?\f,
    ?e => ?\e
  }

  @flag_map %{
    ?i => :caseless,
    ?m => :multiline,
    ?s => :dotall,
    ?x => :extended,
    ?U => :ungreedy
  }

  @reset_off_flags [:caseless, :multiline, :dotall, :extended]

  @leading_verbs %{
    "LF" => {:newline, :lf},
    "CR" => {:newline, :cr},
    "CRLF" => {:newline, :crlf},
    "ANYCRLF" => {:newline, :anycrlf},
    "ANY" => {:newline, :any},
    "NUL" => {:newline, :nul},
    "UTF" => {:unicode, true},
    "UTF8" => {:unicode, true},
    "UCP" => {:ucp, true},
    "BSR_ANYCRLF" => {:bsr, :anycrlf},
    "BSR_UNICODE" => {:bsr, :unicode}
  }

  @posix_classes %{
    "alnum" => [{:range, {?0, ?9}}, {:range, {?A, ?Z}}, {:range, {?a, ?z}}],
    "alpha" => [{:range, {?A, ?Z}}, {:range, {?a, ?z}}],
    "ascii" => [{:range, {0, 127}}],
    "blank" => [{:meta_sequence, :blank}],
    "cntrl" => [{:range, {0, 31}}, {:literal, 127}],
    "digit" => [{:range, {?0, ?9}}],
    "graph" => [{:range, {33, 126}}],
    "lower" => [{:range, {?a, ?z}}],
    "print" => [{:range, {32, 126}}],
    "punct" => [
      {:range, {33, 47}},
      {:range, {58, 64}},
      {:range, {91, 96}},
      {:range, {123, 126}}
    ],
    "space" => [{:meta_sequence, :space}],
    "upper" => [{:range, {?A, ?Z}}],
    "word" => [{:meta_sequence, :word}],
    "xdigit" => [{:range, {?0, ?9}}, {:range, {?A, ?F}}, {:range, {?a, ?f}}]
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

  @type unicode_property :: {:unicode_property, :positive | :negative, String.t()}
  @type posix_class :: {:posix_class, String.t()}

  @type special_quantifier :: :star | :plus | :question
  @type range_quantifier :: {non_neg_integer(), non_neg_integer() | nil}
  @type quantifier ::
          {:quantifier, special_quantifier() | range_quantifier(), :greedy | :lazy | :possessive}

  @type character_class ::
          {:character_class, :negative | :positive,
           [
             range()
             | literal()
             | meta_sequence()
             | unicode_property()
             | posix_class()
             | character_class()
           ]}

  @type token ::
          :lparen
          | :rparen
          | {:capture_start, pos_integer()}
          | {:scoped_flags_start, [atom()], [atom()]}
          | {:lookahead_start, :positive}
          | {:lookbehind_start, :positive}
          | {:backref, pos_integer()}
          | :union
          | :empty
          | :any_character
          | :generic_newline
          | :word_boundary
          | :non_word_boundary
          | range()
          | literal()
          | meta_sequence()
          | unicode_property()
          | posix_class()
          | quantifier()
          | character_class()
          | :concat
          | :string_start
          | :string_end
          | :string_end_or_newline
          | :line_start
          | :line_end
          | {:non_token, atom()}

  @type tokenized :: [token()]

  @doc """
  Extracts leading PCRE option verbs such as `(*ANYCRLF)`, `(*UTF)`, `(*UCP)`.
  """
  @spec extract_leading_verbs(String.t()) :: {map(), String.t()}
  def extract_leading_verbs(pattern) when is_binary(pattern) do
    extract_verbs_loop(pattern, %{})
  end

  defp extract_verbs_loop("(*" <> rest = full, acc) do
    case :binary.split(rest, ")") do
      [verb, after_verb] ->
        case Map.fetch(@leading_verbs, verb) do
          {:ok, {key, val}} -> extract_verbs_loop(after_verb, Map.put(acc, key, val))
          :error -> {acc, full}
        end

      _ ->
        {acc, full}
    end
  end

  defp extract_verbs_loop(pattern, acc), do: {acc, pattern}

  @doc """
  Tokenizes a regular expression.
  """
  @spec tokenize(String.t(), Keyword.t()) :: tokenized()
  def tokenize(pattern, opts \\ []) when is_binary(pattern) and is_list(opts) do
    {verbs, stripped} = extract_leading_verbs(pattern)
    ucp? = Keyword.get(opts, :ucp, false) or Map.get(verbs, :ucp, false)
    codepoints = to_codepoints(stripped)
    info = analyze_pattern(codepoints)

    st = %{
      total_captures: info.total_captures,
      has_backrefs?: info.has_backrefs?,
      named_groups: info.named_groups,
      ucp?: ucp?,
      reject_non_ascii_byte_escapes?: Keyword.get(opts, :reject_non_ascii_byte_escapes, false),
      next_capture: 1,
      completed: MapSet.new(),
      paren_stack: []
    }

    tokenize(codepoints, [], st)
  end

  # Base case, finished parsing
  defp tokenize([], [], _st), do: []

  defp tokenize([], acc, _st) do
    acc
    |> Enum.reverse()
    |> desugar_inline_flags()
    |> add_empty()
    |> add_concat()
  end

  # Line and string delimiters
  defp tokenize([?\\, ?A | rest], acc, st), do: tokenize(rest, [:string_start | acc], st)
  defp tokenize([?^ | rest], acc, st), do: tokenize(rest, [:line_start | acc], st)
  defp tokenize([?$ | rest], acc, st), do: tokenize(rest, [:line_end | acc], st)
  defp tokenize([?\\, ?z | rest], acc, st), do: tokenize(rest, [:string_end | acc], st)
  defp tokenize([?\\, ?Z | rest], acc, st), do: tokenize(rest, [:string_end_or_newline | acc], st)

  # Word boundaries
  defp tokenize([?\\, ?b | rest], acc, st), do: tokenize(rest, [:word_boundary | acc], st)
  defp tokenize([?\\, ?B | rest], acc, st), do: tokenize(rest, [:non_word_boundary | acc], st)

  # Generic newline \R
  defp tokenize([?\\, ?R | rest], acc, st), do: tokenize(rest, [:generic_newline | acc], st)

  # Unicode property escapes \p{...}, \P{...}, \pL, \PL
  defp tokenize([?\\, p | rest], acc, st) when p in [?p, ?P] do
    case parse_unicode_property(rest, p == ?p) do
      {:ok, token, remaining} -> tokenize(remaining, [token | acc], st)
      :error -> raise UnsupportedToken, token: <<?\\, p>>
    end
  end

  # Parentheses & special groups
  defp tokenize([?(, ??, ?= | rest], acc, st) do
    tokenize(rest, [{:lookahead_start, :positive} | acc], push_paren(st, :other))
  end

  defp tokenize([?(, ??, ?<, ?= | rest], acc, st) do
    tokenize(rest, [{:lookbehind_start, :positive} | acc], push_paren(st, :other))
  end

  # Negative lookahead, ignore body (advancing capture indices) and mark for post-filter
  defp tokenize([?(, ??, ?! | rest], acc, st) do
    {body, remaining} = discard_zero_width_assertion_with_body(rest)
    next_st = advance_discarded_captures(st, body)
    tokenize(remaining, [{:non_token, :negative_lookahead} | acc], next_st)
  end

  # Negative lookbehind, ignore body (advancing capture indices) and mark for post-filter
  defp tokenize([?(, ??, ?<, ?! | rest], acc, st) do
    {body, remaining} = discard_zero_width_assertion_with_body(rest)
    next_st = advance_discarded_captures(st, body)
    tokenize(remaining, [{:non_token, :negative_lookbehind} | acc], next_st)
  end

  defp tokenize([?(, ??, ?> | rest], acc, st) do
    Logger.warning("atomic group found, values will be generated from the first pattern option")
    {first_branch, discarded, after_group} = atomic_group(rest, [])
    discarded_caps = if(discarded == [], do: 0, else: analyze_pattern(discarded).total_captures)
    next_st = push_paren(st, {:atomic_group, discarded_caps})
    tokenize(first_branch ++ [?) | after_group], [:lparen | acc], next_st)
  end

  # Non-capture group
  defp tokenize([?(, ??, ?: | rest], acc, st) do
    tokenize(rest, [:lparen | acc], push_paren(st, :other))
  end

  # Branch reset group (?|...)
  defp tokenize([?(, ??, ?| | rest], acc, st) do
    entry = {:branch_reset, st.next_capture, st.next_capture}
    tokenize(rest, [:lparen | acc], push_paren(st, entry))
  end

  # Python-style named capture group (?P<name>...)
  defp tokenize([?(, ??, ?P, ?< | rest], acc, st) do
    open_capture_group(discard_until(rest, ?>), acc, st)
  end

  # Python-style named backreference (?P=name)
  defp tokenize([?(, ??, ?P, ?= | rest], acc, st) do
    {name, remaining} = take_until_char(rest, ?))
    token = resolve_named_backref(name, st, "(?P=#{name})")
    tokenize(remaining, [token | acc], st)
  end

  # Named capture group (?<name>...)
  defp tokenize([?(, ??, ?< | rest], acc, st) do
    open_capture_group(discard_until(rest, ?>), acc, st)
  end

  # Named capture group (?'name'...)
  defp tokenize([?(, ??, ?' | rest], acc, st) do
    open_capture_group(discard_until(rest, ?'), acc, st)
  end

  # Inline comment (?# comment )
  defp tokenize([?(, ??, ?# | rest], acc, st), do: tokenize(discard_comment(rest), acc, st)

  # Inline modifiers (?i), (?i:...), (?-m), (?^i:...), etc.
  defp tokenize([?(, ?? | rest], acc, st) do
    case parse_inline_flags(rest) do
      {:standalone, on, off, remaining} ->
        tokenize(remaining, [{:inline_flags, on, off} | acc], st)

      {:scoped, on, off, remaining} ->
        tokenize(remaining, [{:scoped_flags_start, on, off} | acc], push_paren(st, :other))

      :error ->
        raise UnsupportedToken, token: extract_unsupported_group(rest)
    end
  end

  # Unhandled PCRE verbs (*PRUNE), (*SKIP), mid-pattern verbs, etc.
  defp tokenize([?(, ?* | rest], _, _st) do
    raise UnsupportedToken, token: extract_pcre_verb(rest)
  end

  defp tokenize([?( | rest], acc, st), do: open_capture_group(rest, acc, st)

  defp tokenize([?) | rest], acc, st) do
    tokenize(rest, [:rparen | acc], close_paren(st))
  end

  # Special characters
  defp tokenize([?. | rest], acc, st), do: tokenize(rest, [:any_character | acc], st)

  defp tokenize([?| | rest], acc, st) do
    tokenize(rest, [:union | acc], handle_branch_reset_union(st))
  end

  # Numeric backreferences \1..\9 (or multi-digit octal > total_captures)
  defp tokenize([?\\, d | rest], acc, st) when d in ?1..?9 do
    {digits, after_digits} = take_digits([d | rest], [])
    num = List.to_integer(digits)

    cond do
      length(digits) >= 2 and d in ?1..?7 and octal_digit?(hd(rest)) and num > st.total_captures ->
        {value, remaining} = consume_octal_up_to_three([d | rest])
        validate_byte_escape!(value, st)
        tokenize(remaining, [{:literal, value} | acc], st)

      num <= st.total_captures and MapSet.member?(st.completed, num) ->
        tokenize(after_digits, [{:backref, num} | acc], st)

      true ->
        raise UnsupportedToken, token: <<?\\, d>>
    end
  end

  # Named backreference \k<name>, \k'name', \k{name}
  defp tokenize([?\\, ?k | rest], acc, st) do
    case parse_delimited_name(rest) do
      {:ok, name, remaining} ->
        token = resolve_named_backref(name, st, "\\k")
        tokenize(remaining, [token | acc], st)

      :error ->
        raise UnsupportedToken, token: "\\k"
    end
  end

  # \g backreference: \g1, \g{1}, \g{-1}, \g<name>, \g'name'
  defp tokenize([?\\, ?g | rest], acc, st) do
    case parse_g_backref(rest, st) do
      {:ok, token, remaining} -> tokenize(remaining, [token | acc], st)
      :error -> raise UnsupportedToken, token: "\\g"
    end
  end

  # Quantifiers
  defp tokenize([q, ?? | rest], acc, st) when q in @quantifiers do
    tokenize(rest, [to_quantifier(q, quantifier_mode_lazy()) | acc], st)
  end

  defp tokenize([q, ?+ | rest], acc, st) when q in @quantifiers do
    tokenize(rest, [to_quantifier(q, quantifier_mode_possessive()) | acc], st)
  end

  defp tokenize([q | rest], acc, st) when q in @quantifiers,
    do: tokenize(rest, [to_quantifier(q) | acc], st)

  defp tokenize([?{ | rest], acc, st) do
    case parse_repetition(rest) do
      nil -> tokenize(rest, [literal(?{) | acc], st)
      {token, remaining} -> tokenize(remaining, [token | acc], st)
    end
  end

  defp tokenize([?\\, seq | rest], acc, st) when seq in @meta_sequences do
    tokenize(rest, [to_meta_sequence(seq) | acc], st)
  end

  defp tokenize([?\\, ?Q | rest], acc, st) do
    {quoted_tokens, remaining} = consume_quoted_literals(rest, [])
    tokenize(remaining, quoted_tokens ++ acc, st)
  end

  # Stray \E outside \Q...\E is a PCRE2 no-op
  defp tokenize([?\\, ?E | rest], acc, st), do: tokenize(rest, acc, st)

  defp tokenize([?\\, ?c, char | rest], acc, st) when char in 0x20..0x7E do
    tokenize(rest, [{:literal, control_char(char)} | acc], st)
  end

  defp tokenize([?\\, ?x, ?{ | rest], acc, st) do
    {hex_digits, rest} = consume_until_brace([], rest)
    value = if(hex_digits == "", do: 0, else: String.to_integer(hex_digits, 16))
    validate_byte_escape!(value, st)
    tokenize(rest, [{:literal, value} | acc], st)
  end

  defp tokenize([?\\, ?x | rest], acc, st) do
    {value, remaining} = consume_hex_up_to_two(rest)
    validate_byte_escape!(value, st)
    tokenize(remaining, [{:literal, value} | acc], st)
  end

  defp tokenize([?\\, ?o, ?{ | rest], acc, st) do
    {oct_digits, rest} = consume_until_brace([], rest)
    value = if(oct_digits == "", do: 0, else: String.to_integer(oct_digits, 8))
    validate_byte_escape!(value, st)
    tokenize(rest, [{:literal, value} | acc], st)
  end

  defp tokenize([?\\, ?0 | rest], acc, st) do
    {value, remaining} = consume_octal_up_to_two(rest)
    validate_byte_escape!(value, st)
    tokenize(remaining, [{:literal, value} | acc], st)
  end

  defp tokenize([?\\, char | rest], acc, st) do
    cond do
      Map.has_key?(@escaped_symbols, char) -> @escaped_symbols[char]
      char in @special_symbols -> char
      true -> nil
    end
    |> case do
      nil -> raise UnsupportedToken, token: <<?\\, char::utf8>>
      value -> tokenize(rest, [{:literal, value} | acc], st)
    end
  end

  defp tokenize([?[, ?^ | rest], acc, st) do
    {items, remaining} = character_class(rest, st.ucp?)
    tokenize(remaining, [{:character_class, :negative, items} | acc], st)
  end

  defp tokenize([?[ | rest], acc, st) do
    {items, remaining} = character_class(rest, st.ucp?)
    tokenize(remaining, [{:character_class, :positive, items} | acc], st)
  end

  # Nothing else matched, treat as literal
  defp tokenize([char | rest], acc, st), do: tokenize(rest, [literal(char) | acc], st)

  # Capture group tracking helpers

  defp open_capture_group(rest, acc, st) do
    idx = st.next_capture
    next_st = %{st | next_capture: idx + 1, paren_stack: [{:capture, idx} | st.paren_stack]}
    token = if(st.has_backrefs?, do: {:capture_start, idx}, else: :lparen)
    tokenize(rest, [token | acc], next_st)
  end

  defp push_paren(st, entry), do: %{st | paren_stack: [entry | st.paren_stack]}

  defp close_paren(%{paren_stack: [{:capture, idx} | rest]} = st) do
    %{st | paren_stack: rest, completed: MapSet.put(st.completed, idx)}
  end

  defp close_paren(%{paren_stack: [{:branch_reset, _base, max_idx} | rest]} = st) do
    %{st | paren_stack: rest, next_capture: max(max_idx, st.next_capture)}
  end

  defp close_paren(%{paren_stack: [{:atomic_group, discarded_caps} | rest]} = st) do
    %{st | paren_stack: rest, next_capture: st.next_capture + discarded_caps}
  end

  defp close_paren(%{paren_stack: [_ | rest]} = st), do: %{st | paren_stack: rest}
  defp close_paren(st), do: st

  defp handle_branch_reset_union(%{paren_stack: [{:branch_reset, base, max_idx} | rest]} = st) do
    new_max = max(max_idx, st.next_capture)
    %{st | next_capture: base, paren_stack: [{:branch_reset, base, new_max} | rest]}
  end

  defp handle_branch_reset_union(st), do: st

  defp resolve_named_backref(name, st, error_token) do
    case Map.fetch(st.named_groups, name) do
      {:ok, idx} ->
        if MapSet.member?(st.completed, idx) do
          {:backref, idx}
        else
          raise UnsupportedToken, token: error_token
        end

      :error ->
        raise UnsupportedToken, token: error_token
    end
  end

  defp parse_delimited_name([?< | rest]), do: take_delimited_name(rest, ?>)
  defp parse_delimited_name([?' | rest]), do: take_delimited_name(rest, ?')
  defp parse_delimited_name([?{ | rest]), do: take_delimited_name(rest, ?})
  defp parse_delimited_name(_), do: :error

  defp take_delimited_name(chars, closing) do
    case take_until_char(chars, closing) do
      {"", _} -> :error
      {name, remaining} -> {:ok, name, remaining}
    end
  end

  defp parse_g_backref([?{, ?- | rest], st) do
    {digits, after_digits} = take_digits(rest, [])

    case after_digits do
      [?} | remaining] when digits != [] ->
        resolve_relative_backref(List.to_integer(digits), st, remaining)

      _ ->
        :error
    end
  end

  defp parse_g_backref([?{ | rest], st) do
    {digits, after_digits} = take_digits(rest, [])

    case after_digits do
      [?} | remaining] when digits != [] ->
        resolve_numeric_backref(List.to_integer(digits), st, remaining)

      _ ->
        :error
    end
  end

  defp parse_g_backref([?- | rest], st) do
    {digits, remaining} = take_digits(rest, [])

    if digits != [] do
      resolve_relative_backref(List.to_integer(digits), st, remaining)
    else
      :error
    end
  end

  defp parse_g_backref([d | _] = chars, st) when d in ?1..?9 do
    {digits, remaining} = take_digits(chars, [])
    resolve_numeric_backref(List.to_integer(digits), st, remaining)
  end

  defp parse_g_backref([delim | _] = chars, st) when delim in [?<, ?'] do
    case parse_delimited_name(chars) do
      {:ok, name, remaining} -> {:ok, resolve_named_backref(name, st, "\\g"), remaining}
      :error -> :error
    end
  end

  defp parse_g_backref(_, _st), do: :error

  defp resolve_numeric_backref(num, st, remaining) when num >= 1 do
    if MapSet.member?(st.completed, num) do
      {:ok, {:backref, num}, remaining}
    else
      :error
    end
  end

  defp resolve_numeric_backref(_, _st, _remaining), do: :error

  defp resolve_relative_backref(offset, st, remaining) when offset >= 1 do
    idx = st.next_capture - offset
    resolve_numeric_backref(idx, st, remaining)
  end

  defp resolve_relative_backref(_, _st, _remaining), do: :error

  # Inline flag parsing: (?imsxU-imsxU), (?imsxU-imsxU:...), (?^imsx:...)

  defp parse_inline_flags([?^ | rest]) do
    parse_inline_flags_on(rest, [], @reset_off_flags, true)
  end

  defp parse_inline_flags(chars) do
    parse_inline_flags_on(chars, [], [], false)
  end

  defp parse_inline_flags_on([c | rest], on, off, _saw_flag?) when is_map_key(@flag_map, c) do
    flag = @flag_map[c]
    parse_inline_flags_on(rest, [flag | on], List.delete(off, flag), true)
  end

  defp parse_inline_flags_on([?- | rest], on, off, saw_flag?) do
    parse_inline_flags_off(rest, on, off, saw_flag?)
  end

  defp parse_inline_flags_on([?) | rest], on, off, true) do
    {:standalone, Enum.uniq(Enum.reverse(on)), Enum.uniq(Enum.reverse(off)), rest}
  end

  defp parse_inline_flags_on([?: | rest], on, off, true) do
    {:scoped, Enum.uniq(Enum.reverse(on)), Enum.uniq(Enum.reverse(off)), rest}
  end

  defp parse_inline_flags_on(_, _, _, _), do: :error

  defp parse_inline_flags_off([c | rest], on, off, _saw_flag?) when is_map_key(@flag_map, c) do
    flag = @flag_map[c]
    parse_inline_flags_off(rest, List.delete(on, flag), [flag | off], true)
  end

  defp parse_inline_flags_off([?) | rest], on, off, true) do
    {:standalone, Enum.uniq(Enum.reverse(on)), Enum.uniq(Enum.reverse(off)), rest}
  end

  defp parse_inline_flags_off([?: | rest], on, off, true) do
    {:scoped, Enum.uniq(Enum.reverse(on)), Enum.uniq(Enum.reverse(off)), rest}
  end

  defp parse_inline_flags_off(_, _, _, _), do: :error

  # Desugars standalone {:inline_flags, on, off} into scoped flag groups while
  # preserving alternation precedence and PCRE2 cross-branch flag propagation.
  defp desugar_inline_flags(tokens) do
    if Enum.any?(tokens, &match?({:inline_flags, _, _}, &1)) do
      {result, []} = desugar_group(tokens)
      result
    else
      tokens
    end
  end

  defp desugar_group(tokens) do
    {branches, rest} = split_group_branches(tokens, [], [])

    {rewritten_branches, _final_flags} =
      Enum.map_reduce(branches, {[], []}, &desugar_branch/2)

    {Enum.intersperse(rewritten_branches, :union) |> List.flatten(), rest}
  end

  defp split_group_branches([], cur, acc), do: {Enum.reverse([Enum.reverse(cur) | acc]), []}

  defp split_group_branches([:rparen | rest], cur, acc),
    do: {Enum.reverse([Enum.reverse(cur) | acc]), rest}

  defp split_group_branches([:union | rest], cur, acc) do
    split_group_branches(rest, [], [Enum.reverse(cur) | acc])
  end

  defp split_group_branches([tok | rest], cur, acc) do
    if group_start?(tok) do
      {inner, after_rparen} = desugar_group(rest)
      split_group_branches(after_rparen, [{:group_chunk, tok, inner} | cur], acc)
    else
      split_group_branches(rest, [tok | cur], acc)
    end
  end

  defp desugar_branch(items, {on, off}) do
    {segments, final_flags} = segment_by_flags(items, {on, off}, [], [])

    tokens =
      Enum.flat_map(segments, fn
        {_flags, []} ->
          []

        {{[], []}, seg_items} ->
          expand_group_chunks(seg_items)

        {{seg_on, seg_off}, seg_items} ->
          [{:scoped_flags_start, seg_on, seg_off} | expand_group_chunks(seg_items)] ++ [:rparen]
      end)

    {tokens, final_flags}
  end

  defp segment_by_flags([], flags, cur, acc) do
    {Enum.reverse([{flags, Enum.reverse(cur)} | acc]), flags}
  end

  defp segment_by_flags([{:inline_flags, add_on, add_off} | rest], {on, off}, cur, acc) do
    next_on = ((on -- add_off) ++ add_on) |> Enum.uniq()
    next_off = ((off -- add_on) ++ add_off) |> Enum.uniq()
    next_acc = if(cur == [], do: acc, else: [{{on, off}, Enum.reverse(cur)} | acc])
    segment_by_flags(rest, {next_on, next_off}, [], next_acc)
  end

  defp segment_by_flags([item | rest], flags, cur, acc) do
    segment_by_flags(rest, flags, [item | cur], acc)
  end

  defp expand_group_chunks(items) do
    Enum.flat_map(items, fn
      {:group_chunk, open_tok, inner} -> [open_tok | inner] ++ [:rparen]
      tok -> [tok]
    end)
  end

  # Unicode property escape parser: \p{Name}, \p{^Name}, \P{Name}, \pL, \PL

  defp parse_unicode_property([?{, ?^ | rest], positive?) do
    case take_until_char(rest, ?}) do
      {"", _} -> :error
      {name, remaining} -> {:ok, {:unicode_property, polarity(not positive?), name}, remaining}
    end
  end

  defp parse_unicode_property([?{ | rest], positive?) do
    case take_until_char(rest, ?}) do
      {"", _} -> :error
      {name, remaining} -> {:ok, {:unicode_property, polarity(positive?), name}, remaining}
    end
  end

  defp parse_unicode_property([c | rest], positive?) when c in ?A..?Z or c in ?a..?z do
    {:ok, {:unicode_property, polarity(positive?), <<c>>}, rest}
  end

  defp parse_unicode_property(_, _), do: :error

  defp polarity(true), do: :positive
  defp polarity(false), do: :negative

  # Shared scanner step for group-skipping helpers (atomic groups, lookarounds, pattern pre-scan).
  defp scan_step([?\\, ?E | rest], {:quoted, return_state}) do
    {:opaque, [?E, ?\\], rest, return_state}
  end

  defp scan_step([c | rest], {:quoted, :class_start}), do: {:opaque, [c], rest, {:quoted, :class}}

  defp scan_step([c | rest], {:quoted, return_state}),
    do: {:opaque, [c], rest, {:quoted, return_state}}

  defp scan_step([?) | rest], :inline_comment), do: {:opaque, [?)], rest, :normal}
  defp scan_step([c | rest], :inline_comment), do: {:opaque, [c], rest, :inline_comment}

  defp scan_step([?\\, ?Q | rest], state) when state in [:class_start, :class] do
    {:opaque, [?Q, ?\\], rest, {:quoted, state}}
  end

  defp scan_step([?\\, ?E | rest], :class_start) do
    {:opaque, [?E, ?\\], rest, :class_start}
  end

  defp scan_step([?\\, c | rest], state) when state in [:class_start, :class] do
    {:opaque, [c, ?\\], rest, :class}
  end

  defp scan_step([?[, ?: | rest], state) when state in [:class_start, :class] do
    case consume_posix_raw(rest, [?:, ?[]) do
      {:ok, consumed_rev, remaining} -> {:opaque, consumed_rev, remaining, :class}
      :error -> {:opaque, [?:, ?[], rest, :class}
    end
  end

  defp scan_step([?] | rest], :class_start), do: {:opaque, [?]], rest, :class}
  defp scan_step([?] | rest], :class), do: {:opaque, [?]], rest, :normal}

  defp scan_step([c | rest], state) when state in [:class_start, :class] do
    {:opaque, [c], rest, :class}
  end

  defp scan_step([?\\, ?Q | rest], :normal), do: {:opaque, [?Q, ?\\], rest, {:quoted, :normal}}
  defp scan_step([?(, ??, ?# | rest], :normal), do: {:opaque, [?#, ??, ?(], rest, :inline_comment}
  defp scan_step([?[, ?^ | rest], :normal), do: {:opaque, [?^, ?[], rest, :class_start}
  defp scan_step([?[ | rest], :normal), do: {:opaque, [?[], rest, :class_start}
  defp scan_step(_chars, :normal), do: :normal_char

  defp consume_posix_raw([?^ | rest], acc), do: consume_posix_raw_name(rest, [?^ | acc], 0)
  defp consume_posix_raw(rest, acc), do: consume_posix_raw_name(rest, acc, 0)

  defp consume_posix_raw_name([?:, ?] | rest], acc, len) when len > 0 do
    {:ok, [?], ?: | acc], rest}
  end

  defp consume_posix_raw_name([c | rest], acc, len) when c in ?a..?z do
    consume_posix_raw_name(rest, [c | acc], len + 1)
  end

  defp consume_posix_raw_name(_rest, _acc, _len), do: :error

  # Pre-scans the pattern for capture count, named capture map, and presence of backreferences.
  defp analyze_pattern(chars) do
    init = %{
      next: 1,
      max_cap: 0,
      named_groups: %{},
      numeric_refs: [],
      has_named_or_g_ref?: false,
      stack: []
    }

    res = analyze_loop(chars, :normal, init)
    total = max(res.max_cap, res.next - 1)

    has_numeric_ref? =
      Enum.any?(res.numeric_refs, fn {num, is_multi_octal?} ->
        not is_multi_octal? or num <= total
      end)

    %{
      total_captures: total,
      has_backrefs?: res.has_named_or_g_ref? or has_numeric_ref?,
      named_groups: res.named_groups
    }
  end

  defp analyze_loop([], _state, st), do: st

  defp analyze_loop(chars, state, st) do
    case scan_step(chars, state) do
      {:opaque, _consumed, rest, next_state} -> analyze_loop(rest, next_state, st)
      :normal_char -> analyze_normal(chars, st)
    end
  end

  defp analyze_normal([?\\, d | rest], st) when d in ?1..?9 do
    {digits, after_digits} = take_digits([d | rest], [])
    num = List.to_integer(digits)
    is_multi_octal? = length(digits) >= 2 and d in ?1..?7 and octal_digit?(hd(rest))

    analyze_loop(after_digits, :normal, %{
      st
      | numeric_refs: [{num, is_multi_octal?} | st.numeric_refs]
    })
  end

  defp analyze_normal([?\\, c | rest], st) when c in [?k, ?g] do
    analyze_loop(rest, :normal, %{st | has_named_or_g_ref?: true})
  end

  defp analyze_normal([?\\, _c | rest], st), do: analyze_loop(rest, :normal, st)

  defp analyze_normal([?(, ??, ?P, ?= | rest], st) do
    analyze_loop(rest, :normal, %{st | has_named_or_g_ref?: true})
  end

  defp analyze_normal([?(, ??, ?P, ?< | rest], st) do
    {name, remaining} = take_until_char(rest, ?>)
    analyze_loop(remaining, :normal, record_named_capture(st, name))
  end

  defp analyze_normal([?(, ??, ?<, c | rest], st) when c not in [?=, ?!] do
    {name, remaining} = take_until_char([c | rest], ?>)
    analyze_loop(remaining, :normal, record_named_capture(st, name))
  end

  defp analyze_normal([?(, ??, ?' | rest], st) do
    {name, remaining} = take_until_char(rest, ?')
    analyze_loop(remaining, :normal, record_named_capture(st, name))
  end

  defp analyze_normal([?(, ??, ?| | rest], st) do
    entry = {:branch_reset, st.next, st.next}
    analyze_loop(rest, :normal, %{st | stack: [entry | st.stack]})
  end

  defp analyze_normal([?(, ?? | rest], st) do
    analyze_loop(rest, :normal, %{st | stack: [:other | st.stack]})
  end

  defp analyze_normal([?(, ?* | rest], st) do
    analyze_loop(rest, :normal, %{st | stack: [:other | st.stack]})
  end

  defp analyze_normal([?( | rest], st) do
    idx = st.next

    analyze_loop(rest, :normal, %{
      st
      | next: idx + 1,
        max_cap: max(st.max_cap, idx),
        stack: [:cap | st.stack]
    })
  end

  defp analyze_normal([?| | rest], %{stack: [{:branch_reset, base, max_idx} | tail]} = st) do
    new_max = max(max_idx, st.next)

    analyze_loop(rest, :normal, %{st | next: base, stack: [{:branch_reset, base, new_max} | tail]})
  end

  defp analyze_normal([?) | rest], %{stack: [{:branch_reset, _base, max_idx} | tail]} = st) do
    analyze_loop(rest, :normal, %{st | next: max(max_idx, st.next), stack: tail})
  end

  defp analyze_normal([?) | rest], %{stack: [_ | tail]} = st) do
    analyze_loop(rest, :normal, %{st | stack: tail})
  end

  defp analyze_normal([_ | rest], st), do: analyze_loop(rest, :normal, st)

  defp record_named_capture(st, name) do
    idx = st.next

    %{
      st
      | next: idx + 1,
        max_cap: max(st.max_cap, idx),
        named_groups: Map.put_new(st.named_groups, name, idx),
        stack: [:cap | st.stack]
    }
  end

  defp discard_zero_width_assertion_with_body(chars, acc \\ [], depth \\ 0, state \\ :normal)

  defp discard_zero_width_assertion_with_body(chars, acc, depth, state) do
    case scan_step(chars, state) do
      {:opaque, consumed_rev, rest, next_state} ->
        discard_zero_width_assertion_with_body(rest, consumed_rev ++ acc, depth, next_state)

      :normal_char ->
        case chars do
          [?\\, c | rest] ->
            discard_zero_width_assertion_with_body(rest, [c, ?\\ | acc], depth, :normal)

          [?( | rest] ->
            discard_zero_width_assertion_with_body(rest, [?( | acc], depth + 1, :normal)

          [?) | rest] when depth == 0 ->
            {Enum.reverse(acc), rest}

          [?) | rest] ->
            discard_zero_width_assertion_with_body(rest, [?) | acc], depth - 1, :normal)

          [c | rest] ->
            discard_zero_width_assertion_with_body(rest, [c | acc], depth, :normal)
        end
    end
  end

  defp advance_discarded_captures(st, body) do
    inner_caps = analyze_pattern(body).total_captures
    %{st | next_capture: st.next_capture + inner_caps}
  end

  defp validate_byte_escape!(value, %{reject_non_ascii_byte_escapes?: true}) when value > 127 do
    raise ArgumentError,
          "non-ASCII byte escape (0x#{Integer.to_string(value, 16)}) requires the /u (unicode) modifier for valid UTF-8 generation"
  end

  defp validate_byte_escape!(_value, _st), do: :ok

  defp discard_until([target | rest], target), do: rest
  defp discard_until([_ | rest], target), do: discard_until(rest, target)

  defp take_until_char(chars, target), do: take_until_char(chars, target, [])
  defp take_until_char([], _target, acc), do: {acc |> Enum.reverse() |> List.to_string(), []}

  defp take_until_char([target | rest], target, acc),
    do: {acc |> Enum.reverse() |> List.to_string(), rest}

  defp take_until_char([c | rest], target, acc), do: take_until_char(rest, target, [c | acc])

  defp discard_comment([?) | rest]), do: rest
  defp discard_comment([_ | rest]), do: discard_comment(rest)

  defp atomic_group(chars, acc, depth \\ 0, state \\ :normal)

  defp atomic_group(chars, acc, depth, state) do
    case scan_step(chars, state) do
      {:opaque, consumed_rev, rest, next_state} ->
        atomic_group(rest, consumed_rev ++ acc, depth, next_state)

      :normal_char ->
        case chars do
          [?\\, c | rest] ->
            atomic_group(rest, [c, ?\\ | acc], depth, :normal)

          [?( | rest] ->
            atomic_group(rest, [?( | acc], depth + 1, :normal)

          [?| | rest] when depth == 0 ->
            {discarded, after_group} =
              discard_zero_width_assertion_with_body(rest, [], 0, :normal)

            {Enum.reverse(acc), discarded, after_group}

          [?) | rest] when depth == 0 ->
            {Enum.reverse(acc), [], rest}

          [?) | rest] ->
            atomic_group(rest, [?) | acc], depth - 1, :normal)

          [c | rest] ->
            atomic_group(rest, [c | acc], depth, :normal)
        end
    end
  end

  # Character class parsing

  defp character_class(pattern, ucp?), do: character_class_loop(pattern, false, true, [], ucp?)

  defp character_class_loop(chars, in_quote?, first?, items, ucp?) do
    case next_class_element(chars, in_quote?, first?, ucp?) do
      {:close, rest} ->
        {Enum.reverse(items), rest}

      {:tokens, tokens, rest, next_quote?} ->
        character_class_loop(rest, next_quote?, false, Enum.reverse(tokens) ++ items, ucp?)

      {:literal, low, rest, next_quote?} ->
        handle_class_literal(low, rest, next_quote?, items, ucp?)
    end
  end

  defp handle_class_literal(low, rest, in_quote?, items, ucp?) do
    case peek_unquoted_dash(rest, in_quote?) do
      {:dash, after_dash} ->
        handle_class_range(low, after_dash, items, ucp?)

      :no_dash ->
        character_class_loop(rest, in_quote?, false, [literal(low) | items], ucp?)
    end
  end

  defp handle_class_range(low, after_dash, items, ucp?) do
    case next_class_element(after_dash, false, false, ucp?) do
      {:close, remaining} ->
        {Enum.reverse([literal(?-), literal(low) | items]), remaining}

      {:literal, high, remaining, next_quote?} when low <= high ->
        character_class_loop(remaining, next_quote?, false, [{:range, {low, high}} | items], ucp?)

      {:literal, high, _remaining, _next_quote?} ->
        raise UnsupportedToken, token: <<low::utf8, ?-, high::utf8>>

      {:tokens, tokens, remaining, next_quote?} ->
        character_class_loop(
          remaining,
          next_quote?,
          false,
          Enum.reverse(tokens) ++ [literal(?-), literal(low) | items],
          ucp?
        )
    end
  end

  defp peek_unquoted_dash([?\\, ?E | rest], true), do: peek_unquoted_dash(rest, false)
  defp peek_unquoted_dash(_chars, true), do: :no_dash
  defp peek_unquoted_dash([?\\, ?E | rest], false), do: peek_unquoted_dash(rest, false)
  defp peek_unquoted_dash([?\\, ?Q, ?\\, ?E | rest], false), do: peek_unquoted_dash(rest, false)
  defp peek_unquoted_dash([?- | rest], false), do: {:dash, rest}
  defp peek_unquoted_dash(_chars, false), do: :no_dash

  defp next_class_element([?\\, ?E | rest], true, first?, ucp?),
    do: next_class_element(rest, false, first?, ucp?)

  defp next_class_element([ch | rest], true, _first?, _ucp?), do: {:literal, ch, rest, true}

  defp next_class_element([?\\, ?Q | rest], false, first?, ucp?),
    do: next_class_element(rest, true, first?, ucp?)

  defp next_class_element([?\\, ?E | rest], false, first?, ucp?),
    do: next_class_element(rest, false, first?, ucp?)

  defp next_class_element([?] | rest], false, false, _ucp?), do: {:close, rest}

  defp next_class_element([?[, ?: | rest] = chars, false, _first?, ucp?) do
    case parse_posix_class(rest, ucp?) do
      {:ok, posix_tokens, remaining} -> {:tokens, posix_tokens, remaining, false}
      :not_posix -> parse_class_atom_element(chars)
    end
  end

  defp next_class_element(chars, false, _first?, _ucp?), do: parse_class_atom_element(chars)

  defp parse_class_atom_element(chars) do
    case parse_class_atom(chars) do
      {:token, token, rest} -> {:tokens, [token], rest, false}
      {:literal, ch, rest} -> {:literal, ch, rest, false}
    end
  end

  defp parse_class_atom([?\\, s | rest]) when s in @meta_sequences do
    {:token, to_meta_sequence(s), rest}
  end

  defp parse_class_atom([?\\, p | rest]) when p in [?p, ?P] do
    case parse_unicode_property(rest, p == ?p) do
      {:ok, token, remaining} -> {:token, token, remaining}
      :error -> raise UnsupportedToken, token: <<?\\, p>>
    end
  end

  defp parse_class_atom([?\\, ?b | rest]), do: {:literal, ?\b, rest}

  defp parse_class_atom([?\\, ?c, char | rest]) when char in 0x20..0x7E do
    {:literal, control_char(char), rest}
  end

  defp parse_class_atom([?\\, ?x, ?{ | rest]) do
    {hex_digits, remaining} = consume_until_brace([], rest)
    value = if(hex_digits == "", do: 0, else: String.to_integer(hex_digits, 16))
    {:literal, value, remaining}
  end

  defp parse_class_atom([?\\, ?x | rest]) do
    {value, remaining} = consume_hex_up_to_two(rest)
    {:literal, value, remaining}
  end

  defp parse_class_atom([?\\, ?o, ?{ | rest]) do
    {oct_digits, remaining} = consume_until_brace([], rest)
    value = if(oct_digits == "", do: 0, else: String.to_integer(oct_digits, 8))
    {:literal, value, remaining}
  end

  defp parse_class_atom([?\\, d | rest]) when d in ?0..?7 do
    {value, remaining} = consume_octal_up_to_three([d | rest])
    {:literal, value, remaining}
  end

  defp parse_class_atom([?\\, s | rest]) when s in @special_symbols, do: {:literal, s, rest}
  defp parse_class_atom([?\\, s | rest]), do: {:literal, Map.get(@escaped_symbols, s, s), rest}
  defp parse_class_atom([char | rest]), do: {:literal, char, rest}

  defp parse_posix_class([?^ | rest], ucp?) do
    case consume_posix_name(rest, []) do
      {:ok, name, remaining} ->
        case posix_tokens(name, ucp?) do
          {:ok, tokens} -> {:ok, [{:character_class, :negative, tokens}], remaining}
          :error -> raise UnsupportedToken, token: "[:^#{name}:]"
        end

      :error ->
        :not_posix
    end
  end

  defp parse_posix_class(rest, ucp?) do
    case consume_posix_name(rest, []) do
      {:ok, name, remaining} ->
        case posix_tokens(name, ucp?) do
          {:ok, tokens} -> {:ok, tokens, remaining}
          :error -> raise UnsupportedToken, token: "[:#{name}:]"
        end

      :error ->
        :not_posix
    end
  end

  defp posix_tokens(name, true) when is_map_key(@posix_classes, name) do
    if name == "ascii" do
      {:ok, [{:range, {0, 127}}]}
    else
      {:ok, [{:posix_class, name}]}
    end
  end

  defp posix_tokens(name, false), do: Map.fetch(@posix_classes, name)
  defp posix_tokens(_, _), do: :error

  defp consume_posix_name([?:, ?] | rest], acc) when acc != [] do
    {:ok, acc |> Enum.reverse() |> List.to_string(), rest}
  end

  defp consume_posix_name([c | rest], acc) when c in ?a..?z do
    consume_posix_name(rest, [c | acc])
  end

  defp consume_posix_name(_, _), do: :error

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

  defp add_empty(tokens), do: add_empty(tokens, nil, [])

  defp add_empty([], :union, acc), do: Enum.reverse([:empty | acc])
  defp add_empty([], _prev_real, acc), do: Enum.reverse(acc)

  defp add_empty([{:non_token, _} = nt | rest], prev_real, acc) do
    add_empty(rest, prev_real, [nt | acc])
  end

  defp add_empty([:union | rest], prev_real, acc) do
    if prev_real in [nil, :line_start, :string_start, :union] or group_start?(prev_real) do
      add_empty(rest, :union, [:union, :empty | acc])
    else
      add_empty(rest, :union, [:union | acc])
    end
  end

  defp add_empty([:rparen | rest], prev_real, acc) do
    if prev_real == :union or group_start?(prev_real) do
      add_empty(rest, :rparen, [:rparen, :empty | acc])
    else
      add_empty(rest, :rparen, [:rparen | acc])
    end
  end

  defp add_empty([suc | rest], :union, acc)
       when suc in [:line_end, :string_end, :string_end_or_newline] do
    add_empty(rest, suc, [suc, :empty | acc])
  end

  defp add_empty([head | rest], _prev_real, acc) do
    add_empty(rest, head, [head | acc])
  end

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

  defp group_start?(:lparen), do: true
  defp group_start?({:capture_start, _}), do: true
  defp group_start?({:scoped_flags_start, _, _}), do: true
  defp group_start?({:lookahead_start, _}), do: true
  defp group_start?({:lookbehind_start, _}), do: true
  defp group_start?(_), do: false

  defp can_end?(:rparen), do: true
  defp can_end?(:empty), do: true
  defp can_end?({:literal, _}), do: true
  defp can_end?({:meta_sequence, _}), do: true
  defp can_end?({:unicode_property, _, _}), do: true
  defp can_end?({:posix_class, _}), do: true
  defp can_end?({:character_class, _, _}), do: true
  defp can_end?(:any_character), do: true
  defp can_end?(:generic_newline), do: true
  defp can_end?({:quantifier, _, _}), do: true
  defp can_end?({:backref, _}), do: true
  defp can_end?(:word_boundary), do: true
  defp can_end?(:non_word_boundary), do: true
  defp can_end?(:line_start), do: true
  defp can_end?(:line_end), do: true
  defp can_end?(:string_start), do: true
  defp can_end?(:string_end), do: true
  defp can_end?(:string_end_or_newline), do: true
  defp can_end?(_), do: false

  defp can_start?(token), do: group_start?(token) or operand_start?(token)

  defp operand_start?(:empty), do: true
  defp operand_start?({:literal, _}), do: true
  defp operand_start?({:meta_sequence, _}), do: true
  defp operand_start?({:unicode_property, _, _}), do: true
  defp operand_start?({:posix_class, _}), do: true
  defp operand_start?({:character_class, _, _}), do: true
  defp operand_start?(:any_character), do: true
  defp operand_start?(:generic_newline), do: true
  defp operand_start?({:backref, _}), do: true
  defp operand_start?(:word_boundary), do: true
  defp operand_start?(:non_word_boundary), do: true
  defp operand_start?(:line_start), do: true
  defp operand_start?(:line_end), do: true
  defp operand_start?(:string_start), do: true
  defp operand_start?(:string_end), do: true
  defp operand_start?(:string_end_or_newline), do: true
  defp operand_start?(_), do: false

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

  defp consume_quoted_literals([], acc), do: {acc, []}
  defp consume_quoted_literals([?\\, ?E | rest], acc), do: {acc, rest}

  defp consume_quoted_literals([ch | rest], acc),
    do: consume_quoted_literals(rest, [literal(ch) | acc])

  defp octal_digit?(d), do: d in ?0..?7

  defp consume_octal_up_to_three([d1, d2, d3 | rest]) do
    cond do
      octal_digit?(d2) and octal_digit?(d3) -> {String.to_integer(<<d1, d2, d3>>, 8), rest}
      octal_digit?(d2) -> {String.to_integer(<<d1, d2>>, 8), [d3 | rest]}
      true -> {String.to_integer(<<d1>>, 8), [d2, d3 | rest]}
    end
  end

  defp consume_octal_up_to_three([d1, d2 | rest]) do
    if octal_digit?(d2) do
      {String.to_integer(<<d1, d2>>, 8), rest}
    else
      {String.to_integer(<<d1>>, 8), [d2 | rest]}
    end
  end

  defp consume_octal_up_to_three([d1 | rest]), do: {String.to_integer(<<d1>>, 8), rest}

  defp consume_octal_up_to_two([d1, d2 | rest]) do
    cond do
      octal_digit?(d1) and octal_digit?(d2) -> {String.to_integer(<<d1, d2>>, 8), rest}
      octal_digit?(d1) -> {String.to_integer(<<d1>>, 8), [d2 | rest]}
      true -> {0, [d1, d2 | rest]}
    end
  end

  defp consume_octal_up_to_two([d1 | rest]) do
    if octal_digit?(d1), do: {String.to_integer(<<d1>>, 8), rest}, else: {0, [d1 | rest]}
  end

  defp consume_octal_up_to_two([]), do: {0, []}

  defp consume_until_brace(acc, [?} | rest]),
    do: {acc |> Enum.reverse() |> List.to_string(), rest}

  defp consume_until_brace(acc, [char | rest]), do: consume_until_brace([char | acc], rest)

  defp to_codepoints(pattern) when is_binary(pattern) do
    for <<cp::utf8 <- pattern>>, do: cp
  end
end
