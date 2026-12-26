defmodule MoreStreamData.RegexGen.Strategy do
  @moduledoc false

  alias MoreStreamData.RegexGen.{AST, Automaton, CharClass, IntervalSet, Tokenizer, Unicode}
  alias MoreStreamData.RegexGen.Tokenizer.{Metadata, Tokens}

  @whitespace ~c"\r\n\t\v\f\s"
  @delimiters Tokens.delimiters()
  @boundaries Tokens.boundaries()
  @all_edge_markers @delimiters ++ @boundaries ++ [:multiline_start, :multiline_end]

  @doc """
  Generates values for the given regex.
  """
  @spec from_regex(String.t() | Regex.t(), Keyword.t()) :: StreamData.t(String.t())
  def from_regex(regex, opts) when is_struct(regex, Regex) do
    options = validate_and_build_opts!(regex, opts)
    source = Regex.source(regex)
    {verbs, stripped_source} = Tokenizer.extract_leading_verbs(source)
    options = merge_verbs(options, verbs)
    validate_universe!(options)

    pattern = maybe_remove_extended(stripped_source, options)

    tokens =
      Tokenizer.tokenize(pattern,
        ucp: :ucp in options[:regex_opts],
        reject_non_ascii_byte_escapes: :unicode not in options[:regex_opts]
      )

    {non_tokens, tokens} = split_tokens(tokens)

    ast = AST.parse(tokens)
    max_length = options[:max_length]

    {gen, needs_filter?} = compile_strategy(ast, options, max_length)

    gen
    |> apply_anchors(options, contains_boundary?(ast))
    |> filter_if_needed(non_tokens, needs_filter?, regex, source, stripped_source, options)
    |> filter_length(max_length)
  end

  def from_regex(regex, opts) when is_binary(regex), do: from_regex(Regex.compile!(regex), opts)

  # Option validation & construction

  defp validate_and_build_opts!(regex, opts) do
    validate_max_length_opt!(opts[:max_length])
    character_set = validate_character_set!(Keyword.get(opts, :character_set, :all))
    fullmatch? = validate_fullmatch!(Keyword.get(opts, :fullmatch?, false))
    alphabet = parse_alphabet!(Keyword.get(opts, :alphabet))

    raw_regex_opts = Regex.opts(regex)
    newline = extract_re_newline(raw_regex_opts)
    bsr = extract_re_bsr(raw_regex_opts)
    regex_opts = Enum.filter(raw_regex_opts, &is_atom/1)

    [
      character_set: character_set,
      fullmatch?: fullmatch?,
      alphabet: alphabet,
      max_length: opts[:max_length],
      regex_opts: regex_opts,
      newline: newline,
      bsr: bsr
    ]
  end

  defp validate_max_length_opt!(nil), do: :ok
  defp validate_max_length_opt!(n) when is_integer(n) and n > 0, do: :ok

  defp validate_max_length_opt!(invalid) do
    raise ArgumentError, "max_length must be a positive integer, got: #{invalid}"
  end

  defp validate_character_set!(cs) when cs in [:all, :printable], do: cs

  defp validate_character_set!(invalid) do
    raise ArgumentError, "character_set must be :all or :printable, got: #{inspect(invalid)}"
  end

  defp validate_fullmatch!(val) when is_boolean(val), do: val

  defp validate_fullmatch!(invalid) do
    raise ArgumentError, "fullmatch? must be a boolean, got: #{inspect(invalid)}"
  end

  defp parse_alphabet!(nil), do: nil

  defp parse_alphabet!(str) when is_binary(str) do
    if not String.valid?(str) or str == "" do
      raise ArgumentError, "alphabet must be a non-empty valid UTF-8 string"
    end

    str |> String.to_charlist() |> IntervalSet.from_codepoints()
  end

  defp parse_alphabet!(lo..hi//step) when step == 1 and lo <= hi do
    if lo < 0 or hi > 0x10_FFFF do
      raise ArgumentError, "alphabet range must be within 0..0x10FFFF"
    end

    set = IntervalSet.difference([{lo, hi}], [{0xD800, 0xDFFF}])

    if IntervalSet.empty?(set) do
      raise ArgumentError, "alphabet must contain at least one valid Unicode scalar value"
    end

    set
  end

  defp parse_alphabet!(%MapSet{} = set), do: parse_alphabet_enum!(MapSet.to_list(set))
  defp parse_alphabet!(list) when is_list(list), do: parse_alphabet_enum!(list)

  defp parse_alphabet!(invalid) do
    raise ArgumentError,
          "alphabet must be a string, range, list, or MapSet of characters, got: #{inspect(invalid)}"
  end

  defp parse_alphabet_enum!([]), do: raise(ArgumentError, "alphabet must not be empty")

  defp parse_alphabet_enum!(items) do
    cps = Enum.map(items, &parse_alphabet_item!/1)
    IntervalSet.from_codepoints(cps)
  end

  defp parse_alphabet_item!(cp)
       when is_integer(cp) and cp >= 0 and cp <= 0x10_FFFF and cp not in 0xD800..0xDFFF do
    cp
  end

  defp parse_alphabet_item!(<<cp::utf8>>), do: cp

  defp parse_alphabet_item!(invalid) do
    raise ArgumentError, "invalid character in alphabet: #{inspect(invalid)}"
  end

  defp validate_universe!(options) do
    if IntervalSet.empty?(CharClass.universe(options)) do
      raise ArgumentError,
            "alphabet contains no valid characters for the active character_set and encoding"
    end
  end

  defp extract_re_newline(regex_opts) do
    case Keyword.get(regex_opts, :newline) do
      mode when mode in [:lf, :cr, :crlf, :anycrlf, :any, :nul] -> mode
      _ -> :lf
    end
  end

  defp extract_re_bsr(regex_opts) do
    cond do
      :bsr_anycrlf in regex_opts -> :anycrlf
      :bsr_unicode in regex_opts -> :unicode
      true -> :unicode
    end
  end

  defp merge_verbs(options, verbs) when map_size(verbs) == 0, do: options

  defp merge_verbs(options, verbs) do
    regex_opts = options[:regex_opts]
    regex_opts = if(Map.get(verbs, :unicode), do: [:unicode | regex_opts], else: regex_opts)
    regex_opts = if(Map.get(verbs, :ucp), do: [:ucp | regex_opts], else: regex_opts)

    options
    |> Keyword.put(:regex_opts, Enum.uniq(regex_opts))
    |> Keyword.put(:newline, Map.get(verbs, :newline, options[:newline]))
    |> Keyword.put(:bsr, Map.get(verbs, :bsr, options[:bsr]))
  end

  # Strategy compilation dispatch: Automaton vs Backref-env vs Direct AST

  defp compile_strategy(ast, options, max_length) do
    cond do
      needs_automaton?(ast, options) ->
        compile_via_automaton(ast, options, max_length)

      has_backref?(ast) ->
        boundary_min = validate_max_length!(ast, options, max_length)
        body_budget = subtract_budget(max_length, boundary_min)
        gen = compile_with_backrefs(ast, options, body_budget)
        boundary_filter? = not is_nil(max_length) and contains_boundary?(ast)
        {gen, may_have_unset_backref?(ast) or boundary_filter?}

      true ->
        boundary_min = validate_max_length!(ast, options, max_length)
        body_budget = subtract_budget(max_length, boundary_min)

        gen =
          ast
          |> from_ast(options, body_budget)
          |> StreamData.map(&to_string_and_metadata(&1, options))

        boundary_filter? = not is_nil(max_length) and contains_boundary?(ast)
        {gen, boundary_filter?}
    end
  end

  defp subtract_budget(nil, _extra), do: nil
  defp subtract_budget(max_length, extra), do: max(0, max_length - extra)

  defp compile_via_automaton(ast, options, max_length) do
    # Keep all word boundaries inside body_ast so Automaton handles them end-to-end
    # (including interactions with inner anchors, lookarounds, and :max_length budgets).
    {body_ast, outer_starts, outer_ends, la_starts, la_ends} =
      strip_automaton_outer_anchors(ast, options)

    body_meta = build_metadata_from_resolved(outer_starts ++ outer_ends, nil, nil, options)

    pad_meta =
      build_metadata_from_resolved(
        outer_starts ++ la_starts ++ outer_ends ++ la_ends,
        nil,
        nil,
        options
      )
      |> lock_edge_padding_if_needed(body_ast, options)

    anc_s = body_meta.anchor_start? or body_meta.line_start?
    anc_e = body_meta.anchor_end? or body_meta.line_end? or body_meta.end_optional_newline?

    {automaton_ast, pad_meta} =
      wrap_unanchored_boundary_padding(body_ast, pad_meta, anc_s, anc_e, options)

    case Automaton.compile(automaton_ast, options, anc_s, anc_e) do
      {:ok, dfa} ->
        gen =
          dfa
          |> Automaton.to_stream_data(max_length)
          |> StreamData.map(fn cps -> {to_string(cps), pad_meta} end)

        {gen, false}

      {:error, :unsatisfiable} ->
        raise ArgumentError, "regex cannot match any string"

      {:error, :too_complex} ->
        fallback_ast = strip_lookarounds(ast)
        boundary_min = validate_max_length!(fallback_ast, options, max_length)
        body_budget = subtract_budget(max_length, boundary_min)

        gen =
          if has_backref?(fallback_ast) do
            compile_with_backrefs(fallback_ast, options, body_budget)
          else
            fallback_ast
            |> from_ast(options, body_budget)
            |> StreamData.map(&to_string_and_metadata(&1, options))
          end

        {gen, true}
    end
  end

  defp strip_automaton_outer_anchors(ast, options) do
    has_la? = has_positive_lookaround?(ast) or has_compound_generic_newline?(ast)
    {starts, ast1} = peel_leading_anchors(ast, options, has_la?)
    {ends, ast2} = peel_trailing_anchors(ast1, options, has_la?)
    la_starts = leading_lookbehind_anchors(ast2, options)
    la_ends = trailing_lookahead_anchors(ast2, options)
    {ast2, starts, ends, la_starts, la_ends}
  end

  defp wrap_unanchored_boundary_padding(body_ast, pad_meta, anc_s, anc_e, options) do
    sigma_star = {:quantifier, :star, :greedy, :sigma}
    crlf_bump? = options[:newline] in [:crlf, :anycrlf, :any]

    {ast1, meta1} =
      if not anc_s and can_reach_start_boundary?(body_ast) do
        {prepend_sigma_star(body_ast, sigma_star, crlf_bump?), %{pad_meta | anchor_start?: true}}
      else
        {body_ast, pad_meta}
      end

    if not anc_e and can_reach_end_boundary?(body_ast) do
      {append_sigma_star(ast1, sigma_star, crlf_bump?), %{meta1 | anchor_end?: true}}
    else
      {ast1, meta1}
    end
  end

  defp prepend_sigma_star({:concat, parts}, sigma_star, true),
    do: {:concat, [sigma_star, :match_start | parts]}

  defp prepend_sigma_star({:concat, parts}, sigma_star, false),
    do: {:concat, [sigma_star | parts]}

  defp prepend_sigma_star(ast, sigma_star, true),
    do: {:concat, [sigma_star, :match_start, ast]}

  defp prepend_sigma_star(ast, sigma_star, false),
    do: {:concat, [sigma_star, ast]}

  defp append_sigma_star({:concat, parts}, sigma_star, true),
    do: {:concat, parts ++ [:match_start, sigma_star]}

  defp append_sigma_star({:concat, parts}, sigma_star, false),
    do: {:concat, parts ++ [sigma_star]}

  defp append_sigma_star(ast, sigma_star, true),
    do: {:concat, [ast, :match_start, sigma_star]}

  defp append_sigma_star(ast, sigma_star, false),
    do: {:concat, [ast, sigma_star]}

  defp lock_edge_padding_if_needed(meta, body_ast, options) do
    meta
    |> lock_start_padding(body_ast, options)
    |> lock_end_padding(body_ast, options)
  end

  defp lock_start_padding(meta, body_ast, options) do
    cond do
      contains_strict_start_anchor?(body_ast, options) ->
        %{meta | anchor_start?: true, line_start?: false}

      not meta.anchor_start? and not meta.line_start? and
          (can_reach_start_anchor?(body_ast) or can_reach_start_boundary?(body_ast)) ->
        %{meta | anchor_start?: true}

      true ->
        meta
    end
  end

  defp lock_end_padding(meta, body_ast, options) do
    cond do
      contains_strict_end_anchor?(body_ast, options) ->
        %{meta | anchor_end?: true, line_end?: false, end_optional_newline?: false}

      not meta.anchor_end? and not meta.line_end? and not meta.end_optional_newline? and
          (can_reach_end_anchor?(body_ast) or can_reach_end_boundary?(body_ast)) ->
        %{meta | anchor_end?: true}

      true ->
        meta
    end
  end

  defp strip_outer_markers(ast, options) do
    has_la? = has_positive_lookaround?(ast) or has_compound_generic_newline?(ast)
    {starts, ast1} = peel_leading_anchors(ast, options, has_la?)
    {ends, ast2} = peel_trailing_anchors(ast1, options, has_la?)
    la_starts = leading_lookbehind_anchors(ast2, options)
    la_ends = trailing_lookahead_anchors(ast2, options)
    meta_probe = build_metadata_from_resolved(starts ++ ends, nil, nil, options)
    skip_wb? = has_la? or min_length(ast2) == 0

    {start_wb, ast3} =
      maybe_peel_start_boundary(
        ast2,
        skip_wb? or meta_probe.anchor_start? or meta_probe.line_start?
      )

    {end_wb, ast4} =
      maybe_peel_end_boundary(
        ast3,
        skip_wb? or meta_probe.anchor_end? or meta_probe.line_end? or
          meta_probe.end_optional_newline?
      )

    {ast4, starts, ends, la_starts, la_ends, start_wb, end_wb}
  end

  defp maybe_peel_start_boundary(ast, true), do: {nil, ast}

  defp maybe_peel_start_boundary(ast, false) do
    case peel_leading_boundary(ast) do
      {wb, rest} when not is_nil(wb) ->
        if can_reach_start_anchor?(rest) or can_reach_start_boundary?(rest),
          do: {nil, ast},
          else: {wb, rest}

      _ ->
        {nil, ast}
    end
  end

  defp maybe_peel_end_boundary(ast, true), do: {nil, ast}

  defp maybe_peel_end_boundary(ast, false) do
    case peel_trailing_boundary(ast) do
      {wb, rest} when not is_nil(wb) ->
        if can_reach_end_anchor?(rest) or can_reach_end_boundary?(rest),
          do: {nil, ast},
          else: {wb, rest}

      _ ->
        {nil, ast}
    end
  end

  defp leading_lookbehind_anchors({:lookbehind, :positive, sub}, opts) do
    {anchors, _} = peel_leading_anchors(sub, opts)
    anchors
  end

  defp leading_lookbehind_anchors({:concat, [first | _]}, opts),
    do: leading_lookbehind_anchors(first, opts)

  defp leading_lookbehind_anchors({:scoped_flags, on, off, sub}, opts),
    do: leading_lookbehind_anchors(sub, CharClass.apply_flags(opts, on, off))

  defp leading_lookbehind_anchors(_, _opts), do: []

  defp trailing_lookahead_anchors({:lookahead, :positive, sub}, opts) do
    {anchors, _} = peel_trailing_anchors(sub, opts)
    anchors
  end

  defp trailing_lookahead_anchors({:concat, parts}, opts),
    do: trailing_lookahead_anchors(List.last(parts), opts)

  defp trailing_lookahead_anchors({:scoped_flags, on, off, sub}, opts),
    do: trailing_lookahead_anchors(sub, CharClass.apply_flags(opts, on, off))

  defp trailing_lookahead_anchors(_, _opts), do: []

  defp peel_leading_anchors(ast, opts, keep_multiline? \\ false)

  defp peel_leading_anchors({:scoped_flags, on, off, sub}, opts, keep_ml?) do
    {anchors, rest} = peel_leading_anchors(sub, CharClass.apply_flags(opts, on, off), keep_ml?)
    {anchors, wrap_scoped(on, off, rest)}
  end

  defp peel_leading_anchors({:capture, idx, sub}, opts, keep_ml?) do
    {anchors, rest} = peel_leading_anchors(sub, opts, keep_ml?)
    {anchors, {:capture, idx, rest}}
  end

  defp peel_leading_anchors({:concat, [first | tail]}, opts, keep_ml?) do
    case peel_leading_anchors(first, opts, keep_ml?) do
      {[], _} ->
        {[], {:concat, [first | tail]}}

      {a1, :empty} ->
        {a2, rest} = peel_leading_anchors(rebuild_concat(tail), opts, keep_ml?)
        {a1 ++ a2, rest}

      {a1, rest_first} ->
        {a1, rebuild_concat([rest_first | tail])}
    end
  end

  defp peel_leading_anchors(:line_start, opts, true) do
    if :multiline in opts[:regex_opts] do
      {[], :line_start}
    else
      {[:string_start], :empty}
    end
  end

  defp peel_leading_anchors(d, opts, _keep_ml?) when d in [:string_start, :line_start] do
    {[resolve_anchor(d, opts)], :empty}
  end

  defp peel_leading_anchors(ast, _opts, _keep_ml?), do: {[], ast}

  defp peel_trailing_anchors(ast, opts, keep_soft? \\ false)

  defp peel_trailing_anchors({:scoped_flags, on, off, sub}, opts, keep_soft?) do
    {anchors, rest} = peel_trailing_anchors(sub, CharClass.apply_flags(opts, on, off), keep_soft?)
    {anchors, wrap_scoped(on, off, rest)}
  end

  defp peel_trailing_anchors({:capture, idx, sub}, opts, keep_soft?) do
    {anchors, rest} = peel_trailing_anchors(sub, opts, keep_soft?)
    {anchors, {:capture, idx, rest}}
  end

  defp peel_trailing_anchors({:concat, parts}, opts, keep_soft?) do
    {init, [last]} = Enum.split(parts, -1)

    case peel_trailing_anchors(last, opts, keep_soft?) do
      {[], _} ->
        {[], {:concat, parts}}

      {a1, :empty} ->
        {a2, rest} = peel_trailing_anchors(rebuild_concat(init), opts, keep_soft?)
        {a2 ++ a1, rest}

      {a1, rest_last} ->
        {a1, rebuild_concat(init ++ [rest_last])}
    end
  end

  defp peel_trailing_anchors(:string_end_or_newline, _opts, true),
    do: {[], :string_end_or_newline}

  defp peel_trailing_anchors(:line_end, opts, true) do
    if :multiline in opts[:regex_opts] do
      {[], :line_end}
    else
      {[:string_end], :empty}
    end
  end

  defp peel_trailing_anchors(d, opts, _keep_soft?)
       when d in [:string_end, :string_end_or_newline, :line_end] do
    {[resolve_anchor(d, opts)], :empty}
  end

  defp peel_trailing_anchors(ast, _opts, _keep_soft?), do: {[], ast}

  defp resolve_anchor(:line_start, opts) do
    if(:multiline in opts[:regex_opts], do: :multiline_start, else: :string_start)
  end

  defp resolve_anchor(:line_end, opts) do
    if(:multiline in opts[:regex_opts], do: :multiline_end, else: :string_end)
  end

  defp resolve_anchor(other, _opts), do: other

  defp peel_leading_boundary({:scoped_flags, on, off, sub}) do
    {b, rest} = peel_leading_boundary(sub)
    {b, wrap_scoped(on, off, rest)}
  end

  defp peel_leading_boundary({:capture, idx, sub}) do
    {b, rest} = peel_leading_boundary(sub)
    {b, {:capture, idx, rest}}
  end

  defp peel_leading_boundary({:concat, [b | tail]}) when b in @boundaries do
    {b, rebuild_concat(tail)}
  end

  defp peel_leading_boundary({:concat, [first | tail]}) do
    case peel_leading_boundary(first) do
      {nil, _} -> {nil, {:concat, [first | tail]}}
      {b, :empty} -> {b, rebuild_concat(tail)}
      {b, rest_first} -> {b, rebuild_concat([rest_first | tail])}
    end
  end

  defp peel_leading_boundary(ast), do: {nil, ast}

  defp peel_trailing_boundary({:scoped_flags, on, off, sub}) do
    {b, rest} = peel_trailing_boundary(sub)
    {b, wrap_scoped(on, off, rest)}
  end

  defp peel_trailing_boundary({:capture, idx, sub}) do
    {b, rest} = peel_trailing_boundary(sub)
    {b, {:capture, idx, rest}}
  end

  defp peel_trailing_boundary({:concat, parts}) do
    {init, [last]} = Enum.split(parts, -1)

    case last do
      b when b in @boundaries ->
        {b, rebuild_concat(init)}

      _ ->
        case peel_trailing_boundary(last) do
          {nil, _} -> {nil, {:concat, parts}}
          {b, :empty} -> {b, rebuild_concat(init)}
          {b, rest_last} -> {b, rebuild_concat(init ++ [rest_last])}
        end
    end
  end

  defp peel_trailing_boundary(ast), do: {nil, ast}

  defp wrap_scoped(_on, _off, :empty), do: :empty
  defp wrap_scoped(on, off, ast), do: {:scoped_flags, on, off, ast}

  defp rebuild_concat([]), do: :empty
  defp rebuild_concat([single]), do: single
  defp rebuild_concat(many), do: {:concat, many}

  defp needs_automaton?(ast, options) do
    has_positive_lookaround?(ast) or
      has_compound_generic_newline?(ast) or
      not simple_fast_path_anchors?(ast, options)
  end

  defp has_compound_generic_newline?(:generic_newline), do: false

  defp has_compound_generic_newline?({:concat, parts}),
    do: Enum.any?(parts, &contains_generic_newline?/1) and length(parts) > 1

  defp has_compound_generic_newline?({:quantifier, _, _, sub}), do: contains_generic_newline?(sub)

  defp has_compound_generic_newline?({:union, branches}),
    do: Enum.any?(branches, &has_compound_generic_newline?/1)

  defp has_compound_generic_newline?({:capture, _, sub}), do: has_compound_generic_newline?(sub)

  defp has_compound_generic_newline?({:scoped_flags, _, _, sub}),
    do: has_compound_generic_newline?(sub)

  defp has_compound_generic_newline?(_), do: false

  defp contains_generic_newline?(:generic_newline), do: true

  defp contains_generic_newline?({:concat, parts}),
    do: Enum.any?(parts, &contains_generic_newline?/1)

  defp contains_generic_newline?({:union, branches}),
    do: Enum.any?(branches, &contains_generic_newline?/1)

  defp contains_generic_newline?({:quantifier, _, _, sub}), do: contains_generic_newline?(sub)
  defp contains_generic_newline?({:capture, _, sub}), do: contains_generic_newline?(sub)
  defp contains_generic_newline?({:scoped_flags, _, _, sub}), do: contains_generic_newline?(sub)
  defp contains_generic_newline?(_), do: false

  # The direct AST fast path is sound only when anchors/boundaries appear strictly at the
  # outer edges of a top-level pattern without conflicting, nested, or nullable-boundary interactions.
  defp simple_fast_path_anchors?(ast, options) do
    if contains_anchor?(ast) or contains_boundary?(ast) do
      check_outer_only_anchors(ast, options)
    else
      true
    end
  end

  defp check_outer_only_anchors(ast, options) do
    {leading, middle, trailing} = split_outer_delims(ast)

    meta =
      Metadata.new(leading ++ trailing, options[:regex_opts], fullmatch?: options[:fullmatch?])

    {has_edge_wb?, inner} = pop_outer_boundaries(middle, meta)
    inner_min = min_length(rebuild_concat(inner))
    has_inner? = Enum.any?(inner, &(contains_anchor?(&1) or contains_boundary?(&1)))
    empty_ml_z? = meta.line_start? and meta.end_optional_newline? and inner_min == 0

    not has_inner? and not (has_edge_wb? and inner_min == 0) and not empty_ml_z?
  end

  defp pop_outer_boundaries(middle, meta) do
    allow_start? = not (meta.anchor_start? or meta.line_start?)
    allow_end? = not (meta.anchor_end? or meta.line_end? or meta.end_optional_newline?)
    {first_wb, after_first} = pop_first_boundary(middle, allow_start?)
    {last_wb, inner} = pop_last_boundary(after_first, allow_end?)
    {first_wb != nil or last_wb != nil, inner}
  end

  defp split_outer_delims(ast) do
    parts = if(match?({:concat, _}, ast), do: elem(ast, 1), else: [ast])
    {leading, rest} = Enum.split_while(parts, &(&1 in [:line_start, :string_start]))

    {trailing_rev, middle_rev} =
      rest
      |> Enum.reverse()
      |> Enum.split_while(&(&1 in [:line_end, :string_end, :string_end_or_newline]))

    {leading, Enum.reverse(middle_rev), Enum.reverse(trailing_rev)}
  end

  defp has_positive_lookaround?({:lookahead, :positive, _}), do: true
  defp has_positive_lookaround?({:lookbehind, :positive, _}), do: true

  defp has_positive_lookaround?({:concat, parts}),
    do: Enum.any?(parts, &has_positive_lookaround?/1)

  defp has_positive_lookaround?({:union, branches}),
    do: Enum.any?(branches, &has_positive_lookaround?/1)

  defp has_positive_lookaround?({:quantifier, _, _, sub}), do: has_positive_lookaround?(sub)
  defp has_positive_lookaround?({:capture, _, sub}), do: has_positive_lookaround?(sub)
  defp has_positive_lookaround?({:scoped_flags, _, _, sub}), do: has_positive_lookaround?(sub)
  defp has_positive_lookaround?(_), do: false

  defp contains_anchor?(tok) when tok in @delimiters, do: true
  defp contains_anchor?({:concat, parts}), do: Enum.any?(parts, &contains_anchor?/1)
  defp contains_anchor?({:union, branches}), do: Enum.any?(branches, &contains_anchor?/1)
  defp contains_anchor?({:quantifier, _, _, sub}), do: contains_anchor?(sub)
  defp contains_anchor?({:capture, _, sub}), do: contains_anchor?(sub)
  defp contains_anchor?({:scoped_flags, _, _, sub}), do: contains_anchor?(sub)
  defp contains_anchor?(_), do: false

  defp pop_first_boundary([b | rest], true) when b in @boundaries, do: {b, rest}
  defp pop_first_boundary(list, _), do: {nil, list}

  defp pop_last_boundary(list, true) do
    case List.last(list) do
      b when b in @boundaries -> {b, Enum.drop(list, -1)}
      _ -> {nil, list}
    end
  end

  defp pop_last_boundary(list, _), do: {nil, list}

  defp contains_boundary?(tok) when tok in @boundaries, do: true
  defp contains_boundary?({:concat, parts}), do: Enum.any?(parts, &contains_boundary?/1)
  defp contains_boundary?({:union, branches}), do: Enum.any?(branches, &contains_boundary?/1)
  defp contains_boundary?({:quantifier, _, _, sub}), do: contains_boundary?(sub)
  defp contains_boundary?({:capture, _, sub}), do: contains_boundary?(sub)
  defp contains_boundary?({:scoped_flags, _, _, sub}), do: contains_boundary?(sub)
  defp contains_boundary?({:lookahead, _, sub}), do: contains_boundary?(sub)
  defp contains_boundary?({:lookbehind, _, sub}), do: contains_boundary?(sub)
  defp contains_boundary?(_), do: false

  defp contains_start_anchor?(tok) when tok in [:line_start, :string_start], do: true
  defp contains_start_anchor?({:concat, parts}), do: Enum.any?(parts, &contains_start_anchor?/1)

  defp contains_start_anchor?({:union, branches}),
    do: Enum.any?(branches, &contains_start_anchor?/1)

  defp contains_start_anchor?({:quantifier, _, _, sub}), do: contains_start_anchor?(sub)
  defp contains_start_anchor?({:capture, _, sub}), do: contains_start_anchor?(sub)
  defp contains_start_anchor?({:scoped_flags, _, _, sub}), do: contains_start_anchor?(sub)
  defp contains_start_anchor?({:lookahead, _, sub}), do: contains_start_anchor?(sub)
  defp contains_start_anchor?({:lookbehind, _, sub}), do: contains_start_anchor?(sub)
  defp contains_start_anchor?(_), do: false

  defp contains_end_anchor?(tok)
       when tok in [:line_end, :string_end, :string_end_or_newline],
       do: true

  defp contains_end_anchor?({:concat, parts}), do: Enum.any?(parts, &contains_end_anchor?/1)
  defp contains_end_anchor?({:union, branches}), do: Enum.any?(branches, &contains_end_anchor?/1)
  defp contains_end_anchor?({:quantifier, _, _, sub}), do: contains_end_anchor?(sub)
  defp contains_end_anchor?({:capture, _, sub}), do: contains_end_anchor?(sub)
  defp contains_end_anchor?({:scoped_flags, _, _, sub}), do: contains_end_anchor?(sub)
  defp contains_end_anchor?({:lookahead, _, sub}), do: contains_end_anchor?(sub)
  defp contains_end_anchor?({:lookbehind, _, sub}), do: contains_end_anchor?(sub)
  defp contains_end_anchor?(_), do: false

  defp can_reach_start_anchor?(tok) when tok in [:line_start, :string_start], do: true
  defp can_reach_start_anchor?({:lookbehind, _, sub}), do: contains_start_anchor?(sub)
  defp can_reach_start_anchor?({:lookahead, _, sub}), do: can_reach_start_anchor?(sub)
  defp can_reach_start_anchor?({:capture, _, sub}), do: can_reach_start_anchor?(sub)
  defp can_reach_start_anchor?({:scoped_flags, _, _, sub}), do: can_reach_start_anchor?(sub)
  defp can_reach_start_anchor?({:quantifier, _, _, sub}), do: can_reach_start_anchor?(sub)

  defp can_reach_start_anchor?({:union, branches}),
    do: Enum.any?(branches, &can_reach_start_anchor?/1)

  defp can_reach_start_anchor?({:concat, parts}) do
    can_reach_prefix?(parts, &can_reach_start_anchor?/1) or
      Enum.any?(parts, &has_lookbehind_start_anchor?/1)
  end

  defp can_reach_start_anchor?(_), do: false

  defp has_lookbehind_start_anchor?({:lookbehind, _, sub}), do: contains_start_anchor?(sub)

  defp has_lookbehind_start_anchor?({:concat, parts}),
    do: Enum.any?(parts, &has_lookbehind_start_anchor?/1)

  defp has_lookbehind_start_anchor?({:union, branches}),
    do: Enum.any?(branches, &has_lookbehind_start_anchor?/1)

  defp has_lookbehind_start_anchor?({:capture, _, sub}), do: has_lookbehind_start_anchor?(sub)

  defp has_lookbehind_start_anchor?({:scoped_flags, _, _, sub}),
    do: has_lookbehind_start_anchor?(sub)

  defp has_lookbehind_start_anchor?({:quantifier, _, _, sub}),
    do: has_lookbehind_start_anchor?(sub)

  defp has_lookbehind_start_anchor?(_), do: false

  defp can_reach_end_anchor?(tok)
       when tok in [:line_end, :string_end, :string_end_or_newline],
       do: true

  defp can_reach_end_anchor?({:lookahead, _, sub}), do: contains_end_anchor?(sub)
  defp can_reach_end_anchor?({:lookbehind, _, sub}), do: can_reach_end_anchor?(sub)
  defp can_reach_end_anchor?({:capture, _, sub}), do: can_reach_end_anchor?(sub)
  defp can_reach_end_anchor?({:scoped_flags, _, _, sub}), do: can_reach_end_anchor?(sub)
  defp can_reach_end_anchor?({:quantifier, _, _, sub}), do: can_reach_end_anchor?(sub)

  defp can_reach_end_anchor?({:union, branches}),
    do: Enum.any?(branches, &can_reach_end_anchor?/1)

  defp can_reach_end_anchor?({:concat, parts}) do
    can_reach_prefix?(Enum.reverse(parts), &can_reach_end_anchor?/1) or
      Enum.any?(parts, &has_lookahead_end_anchor?/1)
  end

  defp can_reach_end_anchor?(_), do: false

  defp has_lookahead_end_anchor?({:lookahead, _, sub}), do: contains_end_anchor?(sub)

  defp has_lookahead_end_anchor?({:concat, parts}),
    do: Enum.any?(parts, &has_lookahead_end_anchor?/1)

  defp has_lookahead_end_anchor?({:union, branches}),
    do: Enum.any?(branches, &has_lookahead_end_anchor?/1)

  defp has_lookahead_end_anchor?({:capture, _, sub}), do: has_lookahead_end_anchor?(sub)
  defp has_lookahead_end_anchor?({:scoped_flags, _, _, sub}), do: has_lookahead_end_anchor?(sub)
  defp has_lookahead_end_anchor?({:quantifier, _, _, sub}), do: has_lookahead_end_anchor?(sub)
  defp has_lookahead_end_anchor?(_), do: false

  defp can_reach_start_boundary?(tok) when tok in @boundaries, do: true
  defp can_reach_start_boundary?({:lookbehind, _, sub}), do: contains_boundary?(sub)
  defp can_reach_start_boundary?({:lookahead, _, sub}), do: can_reach_start_boundary?(sub)
  defp can_reach_start_boundary?({:capture, _, sub}), do: can_reach_start_boundary?(sub)
  defp can_reach_start_boundary?({:scoped_flags, _, _, sub}), do: can_reach_start_boundary?(sub)
  defp can_reach_start_boundary?({:quantifier, _, _, sub}), do: can_reach_start_boundary?(sub)

  defp can_reach_start_boundary?({:union, branches}),
    do: Enum.any?(branches, &can_reach_start_boundary?/1)

  defp can_reach_start_boundary?({:concat, parts}) do
    can_reach_prefix?(parts, &can_reach_start_boundary?/1) or
      Enum.any?(parts, &has_lookbehind_boundary?/1)
  end

  defp can_reach_start_boundary?(_), do: false

  defp has_lookbehind_boundary?({:lookbehind, _, sub}), do: contains_boundary?(sub)

  defp has_lookbehind_boundary?({:concat, parts}),
    do: Enum.any?(parts, &has_lookbehind_boundary?/1)

  defp has_lookbehind_boundary?({:union, branches}),
    do: Enum.any?(branches, &has_lookbehind_boundary?/1)

  defp has_lookbehind_boundary?({:capture, _, sub}), do: has_lookbehind_boundary?(sub)
  defp has_lookbehind_boundary?({:scoped_flags, _, _, sub}), do: has_lookbehind_boundary?(sub)
  defp has_lookbehind_boundary?({:quantifier, _, _, sub}), do: has_lookbehind_boundary?(sub)
  defp has_lookbehind_boundary?(_), do: false

  defp can_reach_end_boundary?(tok) when tok in @boundaries, do: true
  defp can_reach_end_boundary?({:lookahead, _, sub}), do: contains_boundary?(sub)
  defp can_reach_end_boundary?({:lookbehind, _, sub}), do: can_reach_end_boundary?(sub)
  defp can_reach_end_boundary?({:capture, _, sub}), do: can_reach_end_boundary?(sub)
  defp can_reach_end_boundary?({:scoped_flags, _, _, sub}), do: can_reach_end_boundary?(sub)
  defp can_reach_end_boundary?({:quantifier, _, _, sub}), do: can_reach_end_boundary?(sub)

  defp can_reach_end_boundary?({:union, branches}),
    do: Enum.any?(branches, &can_reach_end_boundary?/1)

  defp can_reach_end_boundary?({:concat, parts}) do
    can_reach_prefix?(Enum.reverse(parts), &can_reach_end_boundary?/1) or
      Enum.any?(parts, &has_lookahead_boundary?/1)
  end

  defp can_reach_end_boundary?(_), do: false

  defp has_lookahead_boundary?({:lookahead, _, sub}), do: contains_boundary?(sub)
  defp has_lookahead_boundary?({:concat, parts}), do: Enum.any?(parts, &has_lookahead_boundary?/1)

  defp has_lookahead_boundary?({:union, branches}),
    do: Enum.any?(branches, &has_lookahead_boundary?/1)

  defp has_lookahead_boundary?({:capture, _, sub}), do: has_lookahead_boundary?(sub)
  defp has_lookahead_boundary?({:scoped_flags, _, _, sub}), do: has_lookahead_boundary?(sub)
  defp has_lookahead_boundary?({:quantifier, _, _, sub}), do: has_lookahead_boundary?(sub)
  defp has_lookahead_boundary?(_), do: false

  defp can_reach_prefix?([], _pred), do: false

  defp can_reach_prefix?([part | rest], pred) do
    pred.(part) or (min_length(part) == 0 and can_reach_prefix?(rest, pred))
  end

  defp contains_strict_start_anchor?(:string_start, _opts), do: true
  defp contains_strict_start_anchor?(:line_start, opts), do: :multiline not in opts[:regex_opts]

  defp contains_strict_start_anchor?({:concat, parts}, opts),
    do: Enum.any?(parts, &contains_strict_start_anchor?(&1, opts))

  defp contains_strict_start_anchor?({:union, branches}, opts),
    do: Enum.any?(branches, &contains_strict_start_anchor?(&1, opts))

  defp contains_strict_start_anchor?({:quantifier, _, _, sub}, opts),
    do: contains_strict_start_anchor?(sub, opts)

  defp contains_strict_start_anchor?({:capture, _, sub}, opts),
    do: contains_strict_start_anchor?(sub, opts)

  defp contains_strict_start_anchor?({:scoped_flags, on, off, sub}, opts),
    do: contains_strict_start_anchor?(sub, CharClass.apply_flags(opts, on, off))

  defp contains_strict_start_anchor?({:lookahead, _, sub}, opts),
    do: contains_strict_start_anchor?(sub, opts)

  defp contains_strict_start_anchor?({:lookbehind, _, sub}, opts),
    do: contains_strict_start_anchor?(sub, opts)

  defp contains_strict_start_anchor?(_, _opts), do: false

  defp contains_strict_end_anchor?(:string_end, _opts), do: true
  defp contains_strict_end_anchor?(:string_end_or_newline, _opts), do: true
  defp contains_strict_end_anchor?(:line_end, opts), do: :multiline not in opts[:regex_opts]

  defp contains_strict_end_anchor?({:concat, parts}, opts),
    do: Enum.any?(parts, &contains_strict_end_anchor?(&1, opts))

  defp contains_strict_end_anchor?({:union, branches}, opts),
    do: Enum.any?(branches, &contains_strict_end_anchor?(&1, opts))

  defp contains_strict_end_anchor?({:quantifier, _, _, sub}, opts),
    do: contains_strict_end_anchor?(sub, opts)

  defp contains_strict_end_anchor?({:capture, _, sub}, opts),
    do: contains_strict_end_anchor?(sub, opts)

  defp contains_strict_end_anchor?({:scoped_flags, on, off, sub}, opts),
    do: contains_strict_end_anchor?(sub, CharClass.apply_flags(opts, on, off))

  defp contains_strict_end_anchor?({:lookahead, _, sub}, opts),
    do: contains_strict_end_anchor?(sub, opts)

  defp contains_strict_end_anchor?({:lookbehind, _, sub}, opts),
    do: contains_strict_end_anchor?(sub, opts)

  defp contains_strict_end_anchor?(_, _opts), do: false

  defp has_backref?({:backref, _}), do: true
  defp has_backref?({:concat, parts}), do: Enum.any?(parts, &has_backref?/1)
  defp has_backref?({:union, branches}), do: Enum.any?(branches, &has_backref?/1)
  defp has_backref?({:quantifier, _, _, sub}), do: has_backref?(sub)
  defp has_backref?({:capture, _, sub}), do: has_backref?(sub)
  defp has_backref?({:scoped_flags, _, _, sub}), do: has_backref?(sub)
  defp has_backref?({:lookahead, _, sub}), do: has_backref?(sub)
  defp has_backref?({:lookbehind, _, sub}), do: has_backref?(sub)
  defp has_backref?(_), do: false

  defp may_have_unset_backref?({:union, _}), do: true
  defp may_have_unset_backref?({:quantifier, :star, _, _}), do: true
  defp may_have_unset_backref?({:quantifier, :question, _, _}), do: true
  defp may_have_unset_backref?({:quantifier, {0, _}, _, _}), do: true
  defp may_have_unset_backref?({:concat, parts}), do: Enum.any?(parts, &may_have_unset_backref?/1)
  defp may_have_unset_backref?({:capture, _, sub}), do: may_have_unset_backref?(sub)
  defp may_have_unset_backref?({:scoped_flags, _, _, sub}), do: may_have_unset_backref?(sub)
  defp may_have_unset_backref?(_), do: false

  defp strip_lookarounds({:lookahead, _, _}), do: :empty
  defp strip_lookarounds({:lookbehind, _, _}), do: :empty
  defp strip_lookarounds({:concat, parts}), do: {:concat, Enum.map(parts, &strip_lookarounds/1)}

  defp strip_lookarounds({:union, branches}),
    do: {:union, Enum.map(branches, &strip_lookarounds/1)}

  defp strip_lookarounds({:quantifier, q, m, sub}),
    do: {:quantifier, q, m, strip_lookarounds(sub)}

  defp strip_lookarounds({:capture, idx, sub}), do: {:capture, idx, strip_lookarounds(sub)}

  defp strip_lookarounds({:scoped_flags, on, off, sub}),
    do: {:scoped_flags, on, off, strip_lookarounds(sub)}

  defp strip_lookarounds(other), do: other

  # Max-length validation

  defp validate_max_length!(_ast, _options, nil), do: 0

  defp validate_max_length!(ast, options, max_length) do
    {base_min, _caps} = min_length_caps(ast, %{})
    boundary_min = min_boundary_extra(ast, options, max_length)
    min_len = base_min + boundary_min

    if min_len > max_length do
      raise ArgumentError,
            "max_length=#{max_length} but regex requires at least #{min_len} characters"
    end

    boundary_min
  end

  defp min_length_caps(:empty, caps), do: {0, caps}
  defp min_length_caps(d, caps) when d in @delimiters or d in @boundaries, do: {0, caps}
  defp min_length_caps({:lookahead, _, _}, caps), do: {0, caps}
  defp min_length_caps({:lookbehind, _, _}, caps), do: {0, caps}
  defp min_length_caps({:backref, idx}, caps), do: {Map.get(caps, idx, 0), caps}
  defp min_length_caps({:literal, chars}, caps) when is_list(chars), do: {length(chars), caps}

  defp min_length_caps({:capture, idx, sub}, caps) do
    {len, sub_caps} = min_length_caps(sub, caps)
    {len, Map.put(sub_caps, idx, len)}
  end

  defp min_length_caps({:scoped_flags, _, _, sub}, caps), do: min_length_caps(sub, caps)

  defp min_length_caps({:concat, parts}, caps) do
    Enum.reduce(parts, {0, caps}, fn part, {acc_len, acc_caps} ->
      {part_len, next_caps} = min_length_caps(part, acc_caps)
      {acc_len + part_len, next_caps}
    end)
  end

  defp min_length_caps({:union, branches}, caps) do
    results = Enum.map(branches, &min_length_caps(&1, caps))
    min_len = results |> Enum.map(&elem(&1, 0)) |> Enum.min()

    merged_caps =
      results
      |> Enum.map(&elem(&1, 1))
      |> Enum.reduce(fn m, acc ->
        Map.new(for {k, v1} <- acc, Map.has_key?(m, k), do: {k, min(v1, Map.fetch!(m, k))})
      end)

    {min_len, merged_caps}
  end

  defp min_length_caps({:quantifier, :star, _, _}, caps), do: {0, caps}
  defp min_length_caps({:quantifier, :question, _, _}, caps), do: {0, caps}
  defp min_length_caps({:quantifier, {0, _}, _, _}, caps), do: {0, caps}
  defp min_length_caps({:quantifier, :plus, _, expr}, caps), do: min_length_caps(expr, caps)

  defp min_length_caps({:quantifier, {m, _}, _, expr}, caps) do
    {sub_len, next_caps} = min_length_caps(expr, caps)
    {m * sub_len, next_caps}
  end

  defp min_length_caps(_other, caps), do: {1, caps}

  defp min_boundary_extra(ast, options, max_length) do
    {body, starts, ends, _la_s, _la_e, start_wb, end_wb} = strip_outer_markers(ast, options)
    meta = build_metadata_from_resolved(starts ++ ends, start_wb, end_wb, options)

    pre_extra =
      boundary_min_for_edge(
        meta.start_boundary,
        meta.anchor_start? or meta.line_start?,
        edge_word_class(body, :start, options, max_length)
      )

    suf_extra =
      boundary_min_for_edge(
        meta.end_boundary,
        meta.anchor_end? or meta.line_end?,
        edge_word_class(body, :end, options, max_length)
      )

    pre_extra + suf_extra
  end

  defp boundary_min_for_edge(nil, _anchored?, _cls), do: 0
  defp boundary_min_for_edge(_b, true, _cls), do: 0
  defp boundary_min_for_edge(:word_boundary, false, :non_word), do: 1
  defp boundary_min_for_edge(:non_word_boundary, false, :word), do: 1
  defp boundary_min_for_edge(_b, false, _cls), do: 0

  defp edge_word_class({:literal, [cp | _]}, :start, opts, _max), do: cp_word_class(cp, opts)

  defp edge_word_class({:literal, cps}, :end, opts, _max) when cps != [],
    do: cp_word_class(List.last(cps), opts)

  defp edge_word_class(:generic_newline, _side, _opts, _max), do: :non_word

  defp edge_word_class(:any_character, _side, opts, _max),
    do: interval_word_class(CharClass.resolve(:any_character, opts), opts)

  defp edge_word_class({:capture, _, sub}, side, opts, max),
    do: edge_word_class(sub, side, opts, max)

  defp edge_word_class({:scoped_flags, on, off, sub}, side, opts, max) do
    edge_word_class(sub, side, CharClass.apply_flags(opts, on, off), max)
  end

  defp edge_word_class({:concat, parts}, :start, opts, max) do
    case Enum.find(parts, &(min_length(&1) > 0)) do
      nil -> :mixed
      first -> edge_word_class(first, :start, opts, max)
    end
  end

  defp edge_word_class({:concat, parts}, :end, opts, max) do
    case parts |> Enum.reverse() |> Enum.find(&(min_length(&1) > 0)) do
      nil -> :mixed
      last -> edge_word_class(last, :end, opts, max)
    end
  end

  defp edge_word_class({:union, branches}, side, opts, max) do
    feasible =
      if is_nil(max) do
        branches
      else
        case Enum.filter(branches, &(min_length(&1) <= max)) do
          [] -> branches
          ok -> ok
        end
      end

    classes = Enum.map(feasible, &edge_word_class(&1, side, opts, max)) |> Enum.uniq()

    case classes do
      [single] -> single
      _ -> :mixed
    end
  end

  defp edge_word_class({:quantifier, q, _, sub}, side, opts, max) when q == :plus do
    edge_word_class(sub, side, opts, max)
  end

  defp edge_word_class({:quantifier, {m, _}, _, sub}, side, opts, max) when m > 0 do
    edge_word_class(sub, side, opts, max)
  end

  defp edge_word_class(node, _side, opts, _max)
       when is_tuple(node) and
              elem(node, 0) in [
                :meta_sequence,
                :character_class,
                :unicode_property,
                :posix_class,
                :range
              ] do
    interval_word_class(CharClass.resolve(node, opts), opts)
  end

  defp edge_word_class(_other, _side, _opts, _max), do: :mixed

  defp interval_word_class(set, opts) do
    word_set = CharClass.word_set_raw(opts)
    has_word? = not IntervalSet.empty?(IntervalSet.intersection(set, word_set))
    has_non_word? = not IntervalSet.empty?(IntervalSet.difference(set, word_set))

    case {has_word?, has_non_word?} do
      {true, false} -> :word
      {false, true} -> :non_word
      _ -> :mixed
    end
  end

  defp cp_word_class(cp, opts) do
    if(CharClass.word_char?(cp, opts), do: :word, else: :non_word)
  end

  # Direct AST -> StreamData compilation (fast path for regexes without backrefs/automaton)

  defp from_ast(:empty, _opts, _budget), do: StreamData.constant([])

  defp from_ast({:literal, value}, opts, _budget) do
    if :caseless in opts[:regex_opts] do
      caseless_literal(value, opts)
    else
      StreamData.constant(value)
    end
  end

  defp from_ast({:scoped_flags, on, off, sub}, opts, budget) do
    from_ast(sub, CharClass.apply_flags(opts, on, off), budget)
  end

  defp from_ast({:capture, _idx, sub}, opts, budget), do: from_ast(sub, opts, budget)

  defp from_ast({:union, branches}, opts, nil) do
    branches |> Enum.map(&from_ast(&1, opts, nil)) |> StreamData.one_of()
  end

  defp from_ast({:union, branches}, opts, budget) do
    feasible =
      case Enum.filter(branches, &(min_length(&1) <= budget)) do
        [] -> [Enum.min_by(branches, &min_length/1)]
        ok -> ok
      end

    feasible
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

  defp from_ast(:generic_newline, opts, _budget) do
    opts
    |> CharClass.generic_newlines()
    |> Enum.map(&String.to_charlist/1)
    |> StreamData.member_of()
  end

  defp from_ast(:line_start, opts, _budget) do
    if :multiline in opts[:regex_opts] do
      StreamData.constant(:multiline_start)
    else
      StreamData.constant(:string_start)
    end
  end

  defp from_ast(:line_end, opts, _budget) do
    if :multiline in opts[:regex_opts] do
      StreamData.constant(:multiline_end)
    else
      StreamData.constant(:string_end)
    end
  end

  defp from_ast(marker, _opts, _budget)
       when marker in [
              :string_start,
              :string_end,
              :string_end_or_newline,
              :word_boundary,
              :non_word_boundary
            ] do
    StreamData.constant(marker)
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

  defp from_ast(char_node, opts, _budget) do
    char_node |> CharClass.resolve(opts) |> IntervalSet.to_stream_data()
  end

  # Stateful backreference compilation

  defp compile_with_backrefs(ast, opts, max_length) do
    ast
    |> from_ast_env(opts, max_length, %{})
    |> StreamData.map(fn {val, _env} -> to_string_and_metadata(val, opts) end)
  end

  defp from_ast_env({:capture, idx, sub}, opts, budget, env) do
    StreamData.map(from_ast_env(sub, opts, budget, env), fn {val, env1} ->
      captured = extract_codepoints(val)
      {val, Map.put(env1, idx, captured)}
    end)
  end

  defp from_ast_env({:backref, idx}, opts, _budget, env) do
    case Map.fetch(env, idx) do
      {:ok, captured} ->
        gen =
          if :caseless in opts[:regex_opts] do
            caseless_literal(captured, opts)
          else
            StreamData.constant(captured)
          end

        StreamData.map(gen, &{&1, env})

      :error ->
        StreamData.constant({[], env})
    end
  end

  defp from_ast_env({:scoped_flags, on, off, sub}, opts, budget, env) do
    from_ast_env(sub, CharClass.apply_flags(opts, on, off), budget, env)
  end

  defp from_ast_env({:concat, parts}, opts, nil, env) do
    concat_env(parts, opts, nil, env, [])
  end

  defp from_ast_env({:concat, parts}, opts, budget, env) do
    concat_env_budget(pair_with_suffix_mins(parts), opts, budget, env, [])
  end

  defp from_ast_env({:union, branches}, opts, budget, env) do
    feasible =
      if is_nil(budget) do
        branches
      else
        case Enum.filter(branches, &(min_length(&1) <= budget)) do
          [] -> [Enum.min_by(branches, &min_length/1)]
          ok -> ok
        end
      end

    feasible
    |> Enum.map(&from_ast_env(&1, opts, budget, env))
    |> StreamData.one_of()
  end

  defp from_ast_env({:quantifier, quantifier, _mode, expr}, opts, budget, env) do
    {q_min, q_max} = quantifier_bounds(quantifier)

    reps_gen =
      if is_nil(budget) do
        StreamData.sized(fn size ->
          upper = if(is_nil(q_max), do: q_min + size, else: q_max)
          StreamData.integer(q_min..max(q_min, upper))
        end)
      else
        expr_min = min_length(expr)
        max_by_budget = if(expr_min > 0, do: div(budget, expr_min), else: max(q_min, budget))
        effective_max = if(is_nil(q_max), do: max_by_budget, else: min(q_max, max_by_budget))
        StreamData.integer(q_min..max(q_min, effective_max))
      end

    StreamData.bind(reps_gen, fn reps ->
      repeat_env(expr, reps, min_length(expr), opts, budget, env, [])
    end)
  end

  defp from_ast_env(node, opts, budget, env) do
    StreamData.map(from_ast(node, opts, budget), &{&1, env})
  end

  defp concat_env([], _opts, _budget, env, acc), do: StreamData.constant({Enum.reverse(acc), env})

  defp concat_env([part | rest], opts, budget, env, acc) do
    StreamData.bind(from_ast_env(part, opts, budget, env), fn {val, env1} ->
      concat_env(rest, opts, budget, env1, [val | acc])
    end)
  end

  defp concat_env_budget([], _opts, _budget, env, acc),
    do: StreamData.constant({Enum.reverse(acc), env})

  defp concat_env_budget([{part, rest_min} | rest], opts, budget, env, acc) do
    part_budget = max(0, budget - rest_min)

    StreamData.bind(from_ast_env(part, opts, part_budget, env), fn {val, env1} ->
      used = generated_length(val)
      concat_env_budget(rest, opts, max(0, budget - used), env1, [val | acc])
    end)
  end

  defp repeat_env(_expr, 0, _expr_min, _opts, _budget, env, acc) do
    StreamData.constant({Enum.reverse(acc), env})
  end

  defp repeat_env(expr, reps, expr_min, opts, nil, env, acc) do
    StreamData.bind(from_ast_env(expr, opts, nil, env), fn {val, env1} ->
      repeat_env(expr, reps - 1, expr_min, opts, nil, env1, [val | acc])
    end)
  end

  defp repeat_env(expr, reps, expr_min, opts, budget, env, acc) do
    item_budget = max(0, budget - (reps - 1) * expr_min)

    StreamData.bind(from_ast_env(expr, opts, item_budget, env), fn {val, env1} ->
      used = generated_length(val)
      repeat_env(expr, reps - 1, expr_min, opts, max(0, budget - used), env1, [val | acc])
    end)
  end

  defp extract_codepoints(val) do
    val
    |> to_list()
    |> List.flatten()
    |> Enum.filter(&is_integer/1)
  end

  # Quantifier & budget helpers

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
  defp min_length(d) when d in @delimiters or d in @boundaries, do: 0
  defp min_length({:lookahead, _, _}), do: 0
  defp min_length({:lookbehind, _, _}), do: 0
  defp min_length({:backref, _}), do: 0
  defp min_length({:literal, chars}) when is_list(chars), do: length(chars)
  defp min_length({:literal, _char}), do: 1
  defp min_length(:any_character), do: 1
  defp min_length(:generic_newline), do: 1
  defp min_length({:meta_sequence, _}), do: 1
  defp min_length({:unicode_property, _, _}), do: 1
  defp min_length({:posix_class, _}), do: 1
  defp min_length({:character_class, _, _}), do: 1
  defp min_length({:range, _}), do: 1
  defp min_length({:capture, _, sub}), do: min_length(sub)
  defp min_length({:scoped_flags, _, _, sub}), do: min_length(sub)
  defp min_length({:concat, parts}), do: Enum.reduce(parts, 0, &(min_length(&1) + &2))
  defp min_length({:union, branches}), do: branches |> Enum.map(&min_length/1) |> Enum.min()
  defp min_length({:quantifier, :star, _, _}), do: 0
  defp min_length({:quantifier, :question, _, _}), do: 0
  defp min_length({:quantifier, :plus, _, expr}), do: min_length(expr)
  defp min_length({:quantifier, {m, _n}, _, expr}), do: m * min_length(expr)

  defp fixed_length(:empty), do: {:fixed, 0}
  defp fixed_length(d) when d in @delimiters or d in @boundaries, do: {:fixed, 0}
  defp fixed_length({:literal, chars}) when is_list(chars), do: {:fixed, length(chars)}
  defp fixed_length({:literal, _char}), do: {:fixed, 1}
  defp fixed_length(:any_character), do: {:fixed, 1}
  defp fixed_length({:meta_sequence, _}), do: {:fixed, 1}
  defp fixed_length({:unicode_property, _, _}), do: {:fixed, 1}
  defp fixed_length({:posix_class, _}), do: {:fixed, 1}
  defp fixed_length({:character_class, _, _}), do: {:fixed, 1}
  defp fixed_length({:range, _}), do: {:fixed, 1}
  defp fixed_length({:capture, _, sub}), do: fixed_length(sub)
  defp fixed_length({:scoped_flags, _, _, sub}), do: fixed_length(sub)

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

  # Caseless literal generation

  defp caseless_literal(char, opts) when is_integer(char), do: caseless_char(char, opts)

  defp caseless_literal(chars, opts) when is_list(chars) do
    if Enum.any?(chars, &has_case_variants?(&1, opts)) do
      chars |> Enum.map(&caseless_char(&1, opts)) |> StreamData.fixed_list()
    else
      StreamData.constant(chars)
    end
  end

  defp has_case_variants?(c, opts) do
    if :unicode in opts[:regex_opts] do
      length(Unicode.casefold_equivalents(c)) > 1
    else
      c in ?a..?z or c in ?A..?Z
    end
  end

  defp caseless_char(c, opts) do
    variants =
      if :unicode in opts[:regex_opts] do
        Unicode.casefold_equivalents(c)
      else
        caseless_ascii_variants(c)
      end

    variants = filter_variants_by_universe(variants, opts)

    case variants do
      [only] -> StreamData.constant(only)
      many -> StreamData.member_of(many)
    end
  end

  defp caseless_ascii_variants(c) when c in ?a..?z, do: [c, c - 32]
  defp caseless_ascii_variants(c) when c in ?A..?Z, do: [c, c + 32]
  defp caseless_ascii_variants(c), do: [c]

  defp filter_variants_by_universe([_only] = single, _opts), do: single

  defp filter_variants_by_universe(variants, opts) do
    univ = CharClass.universe(opts)

    case Enum.filter(variants, &IntervalSet.member?(univ, &1)) do
      [] -> variants
      filtered -> filtered
    end
  end

  # Anchor, newline mode, word boundary, and fullmatch prefix/suffix handling

  defp build_pad_ctx(opts, has_boundaries?) do
    base = %{
      opts: opts,
      univ_char_gen: opts |> CharClass.universe() |> IntervalSet.to_stream_data(),
      line_breaks: CharClass.line_breaks(opts),
      word_raw: nil,
      word_gen: nil,
      non_word_gen: nil
    }

    if has_boundaries? do
      word_set = CharClass.resolve({:meta_sequence, :word}, opts)
      non_word_set = CharClass.resolve({:meta_sequence, :non_word}, opts)

      %{
        base
        | word_raw: CharClass.word_set_raw(opts),
          word_gen: maybe_interval_gen(word_set),
          non_word_gen: maybe_interval_gen(non_word_set)
      }
    else
      base
    end
  end

  defp maybe_interval_gen([]), do: nil
  defp maybe_interval_gen(set), do: IntervalSet.to_stream_data(set)

  defp apply_anchors(regex_metadata_gen, opts, has_boundaries?) do
    pad_ctx = build_pad_ctx(opts, has_boundaries?)

    if is_nil(opts[:max_length]) do
      StreamData.bind(regex_metadata_gen, fn {str, metadata} ->
        apply_unbounded_pair(str, metadata, pad_ctx)
      end)
    else
      apply_anchors_bounded(regex_metadata_gen, pad_ctx)
    end
  end

  defp apply_unbounded_pair("", metadata, pad_ctx)
       when metadata.start_boundary != nil or metadata.end_boundary != nil do
    boundary = metadata.start_boundary || metadata.end_boundary

    StreamData.tuple({
      empty_match_prefix(boundary, metadata, pad_ctx, nil),
      empty_match_suffix(boundary, metadata, pad_ctx, nil)
    })
    |> StreamData.map(fn {prefix, suffix} -> prefix <> suffix end)
  end

  defp apply_unbounded_pair("", %Metadata{line_start?: true} = metadata, pad_ctx)
       when metadata.line_end? or metadata.anchor_end? or metadata.end_optional_newline? do
    # In PCRE2 /m mode, `^` does not match at EOF after a trailing newline, so an empty match
    # anchored at line_start cannot have a non-empty prefix with an empty suffix.
    {first_cp, last_cp} = {nil, nil}

    StreamData.tuple({
      to_prepend(metadata, first_cp, pad_ctx),
      to_append(metadata, last_cp, pad_ctx)
    })
    |> StreamData.map(fn
      {prefix, ""} when prefix != "" ->
        if metadata.line_end? do
          last_cp = if(String.ends_with?(prefix, "\r"), do: ?\r, else: nil)

          case safe_append_breaks(pad_ctx, last_cp) do
            [br | _] -> prefix <> br
            [] -> ""
          end
        else
          ""
        end

      {prefix, suffix} ->
        if pad_ctx.opts[:newline] in [:anycrlf, :any] and String.ends_with?(prefix, "\r") and
             String.starts_with?(suffix, "\n") do
          prefix <> "\r" <> suffix
        else
          prefix <> suffix
        end
    end)
  end

  defp apply_unbounded_pair(str, metadata, pad_ctx) do
    {first_cp, last_cp} = edge_codepoints(str)

    StreamData.tuple({
      to_prepend(metadata, first_cp, pad_ctx),
      to_append(metadata, last_cp, pad_ctx)
    })
    |> StreamData.map(fn {prefix, suffix} -> prefix <> str <> suffix end)
  end

  defp apply_anchors_bounded(regex_metadata_gen, pad_ctx) do
    opts = pad_ctx.opts

    StreamData.bind(regex_metadata_gen, fn {string, metadata} ->
      left_to_gen = max(0, opts[:max_length] - String.length(string))

      if string == "" and (metadata.start_boundary != nil or metadata.end_boundary != nil) do
        apply_empty_bounded(metadata, pad_ctx, left_to_gen)
      else
        {first_cp, last_cp} = edge_codepoints(string)

        min_pre =
          min_boundary_pad(metadata.start_boundary, metadata.anchor_start?, first_cp, opts)

        min_suf = min_boundary_pad(metadata.end_boundary, metadata.anchor_end?, last_cp, opts)

        if left_to_gen < min_pre + min_suf do
          StreamData.constant(string)
        else
          extra = left_to_gen - min_pre - min_suf

          StreamData.integer(0..extra)
          |> StreamData.bind(fn extra_pre ->
            chars_to_prepend = min_pre + extra_pre
            chars_to_append = min_suf + (extra - extra_pre)

            StreamData.tuple({
              to_prepend_bounded(metadata, first_cp, pad_ctx, chars_to_prepend),
              to_append_bounded(metadata, last_cp, pad_ctx, chars_to_append)
            })
            |> StreamData.map(fn {prefix, suffix} ->
              combine_bounded_empty_multiline(string, prefix, suffix, metadata, pad_ctx)
            end)
          end)
        end
      end
    end)
  end

  defp combine_bounded_empty_multiline("", prefix, "", %Metadata{line_start?: true} = meta, _ctx)
       when prefix != "" and (meta.line_end? or meta.anchor_end? or meta.end_optional_newline?) do
    ""
  end

  defp combine_bounded_empty_multiline(
         "",
         prefix,
         suffix,
         %Metadata{line_start?: true, line_end?: true},
         pad_ctx
       ) do
    if pad_ctx.opts[:newline] in [:anycrlf, :any] and String.ends_with?(prefix, "\r") and
         String.starts_with?(suffix, "\n") do
      ""
    else
      prefix <> suffix
    end
  end

  defp combine_bounded_empty_multiline(string, prefix, suffix, _meta, _ctx),
    do: prefix <> string <> suffix

  defp apply_empty_bounded(metadata, pad_ctx, left_to_gen) do
    boundary = metadata.start_boundary || metadata.end_boundary
    min_pre = if(boundary == :word_boundary and not metadata.anchor_start?, do: 1, else: 0)

    if left_to_gen < min_pre do
      StreamData.constant("")
    else
      extra = left_to_gen - min_pre

      StreamData.integer(0..extra)
      |> StreamData.bind(fn extra_pre ->
        StreamData.tuple({
          empty_match_prefix(boundary, metadata, pad_ctx, min_pre + extra_pre),
          empty_match_suffix(boundary, metadata, pad_ctx, extra - extra_pre)
        })
        |> StreamData.map(fn {prefix, suffix} -> prefix <> suffix end)
      end)
    end
  end

  defp empty_match_prefix(_b, %Metadata{anchor_start?: true}, _pad_ctx, _max),
    do: StreamData.constant("")

  defp empty_match_prefix(_b, _meta, _pad_ctx, 0), do: StreamData.constant("")

  defp empty_match_prefix(:word_boundary, _meta, pad_ctx, max) do
    case pad_ctx.word_gen do
      nil -> raise ArgumentError, "word boundary cannot be satisfied in active alphabet"
      word_gen -> pad_prefix(pad_ctx, word_gen, max)
    end
  end

  defp empty_match_prefix(:non_word_boundary, _meta, pad_ctx, max) do
    case pad_ctx.non_word_gen do
      nil ->
        StreamData.constant("")

      non_word_gen ->
        StreamData.one_of([StreamData.constant(""), pad_prefix(pad_ctx, non_word_gen, max)])
    end
  end

  defp empty_match_suffix(_b, %Metadata{anchor_end?: true}, _pad_ctx, _max),
    do: StreamData.constant("")

  defp empty_match_suffix(_b, _meta, _pad_ctx, 0), do: StreamData.constant("")

  defp empty_match_suffix(_b, _meta, pad_ctx, max) do
    case pad_ctx.non_word_gen do
      nil ->
        StreamData.constant("")

      non_word_gen ->
        StreamData.one_of([StreamData.constant(""), pad_suffix(pad_ctx, non_word_gen, max)])
    end
  end

  defp edge_codepoints(""), do: {nil, nil}

  defp edge_codepoints(str) do
    cps = String.to_charlist(str)
    {hd(cps), List.last(cps)}
  end

  defp min_boundary_pad(nil, _anchored?, _cp, _opts), do: 0
  defp min_boundary_pad(_b, true, _cp, _opts), do: 0
  defp min_boundary_pad(_b, _anchored?, nil, _opts), do: 0

  defp min_boundary_pad(:word_boundary, false, cp, opts) do
    if CharClass.word_char?(cp, opts), do: 0, else: 1
  end

  defp min_boundary_pad(:non_word_boundary, false, cp, opts) do
    if CharClass.word_char?(cp, opts), do: 1, else: 0
  end

  # Prepend generators

  defp to_prepend(%Metadata{anchor_start?: true}, _first_cp, _pad_ctx),
    do: StreamData.constant("")

  defp to_prepend(%Metadata{line_start?: true}, first_cp, pad_ctx) do
    case safe_prepend_breaks(pad_ctx, first_cp) do
      [] ->
        StreamData.constant("")

      breaks ->
        StreamData.tuple(
          {StreamData.list_of(universe_string(pad_ctx)), StreamData.member_of(breaks)}
        )
        |> StreamData.map(fn
          {[], _br} -> ""
          {lines, br} -> Enum.join(lines, br) <> br
        end)
    end
  end

  defp to_prepend(%Metadata{start_boundary: nil}, first_cp, pad_ctx),
    do: safe_unanchored_prefix(universe_string(pad_ctx), first_cp, pad_ctx)

  defp to_prepend(%Metadata{start_boundary: boundary}, first_cp, pad_ctx) do
    boundary_prefix_gen(boundary, first_cp, pad_ctx, nil)
  end

  defp to_prepend_bounded(%Metadata{anchor_start?: true}, _first_cp, _pad_ctx, _max),
    do: StreamData.constant("")

  defp to_prepend_bounded(_metadata, _first_cp, _pad_ctx, 0), do: StreamData.constant("")

  defp to_prepend_bounded(%Metadata{line_start?: true}, first_cp, pad_ctx, max) do
    case safe_prepend_breaks(pad_ctx, first_cp) do
      [] ->
        StreamData.constant("")

      breaks ->
        br_gen = StreamData.member_of(breaks)

        StreamData.one_of([
          StreamData.constant(""),
          StreamData.tuple({universe_string(pad_ctx, max_length: max - 1), br_gen})
          |> StreamData.map(fn {prefix, br} -> prefix <> br end)
        ])
    end
  end

  defp to_prepend_bounded(%Metadata{start_boundary: nil}, first_cp, pad_ctx, max) do
    safe_unanchored_prefix(universe_string(pad_ctx, max_length: max), first_cp, pad_ctx)
  end

  defp to_prepend_bounded(%Metadata{start_boundary: boundary}, first_cp, pad_ctx, max) do
    boundary_prefix_gen(boundary, first_cp, pad_ctx, max)
  end

  # Under CRLF/ANYCRLF/ANY newline modes, PCRE2's unanchored bumpalong never starts a match
  # between \r and \n; strip trailing \r from random prefix when the match begins with \n.
  defp safe_unanchored_prefix(gen, ?\n, pad_ctx) do
    if pad_ctx.opts[:newline] in [:crlf, :anycrlf, :any] do
      StreamData.map(gen, &String.trim_trailing(&1, "\r"))
    else
      gen
    end
  end

  defp safe_unanchored_prefix(gen, _first_cp, _pad_ctx), do: gen

  # Append generators

  defp to_append(%Metadata{anchor_end?: true}, _last_cp, _pad_ctx),
    do: StreamData.constant("")

  defp to_append(%Metadata{end_optional_newline?: true}, last_cp, pad_ctx) do
    case safe_append_breaks(pad_ctx, last_cp) do
      [] -> StreamData.constant("")
      breaks -> StreamData.member_of(["" | breaks])
    end
  end

  defp to_append(%Metadata{line_end?: true}, last_cp, pad_ctx) do
    case safe_append_breaks(pad_ctx, last_cp) do
      [] ->
        StreamData.constant("")

      breaks ->
        StreamData.tuple(
          {StreamData.list_of(universe_string(pad_ctx)), StreamData.member_of(breaks)}
        )
        |> StreamData.map(fn
          {[], _br} -> ""
          {lines, br} -> br <> Enum.join(lines, br)
        end)
    end
  end

  defp to_append(%Metadata{end_boundary: nil}, last_cp, pad_ctx),
    do: safe_unanchored_suffix(universe_string(pad_ctx), last_cp, pad_ctx)

  defp to_append(%Metadata{end_boundary: boundary}, last_cp, pad_ctx) do
    boundary_suffix_gen(boundary, last_cp, pad_ctx, nil)
  end

  defp to_append_bounded(%Metadata{anchor_end?: true}, _last_cp, _pad_ctx, _max),
    do: StreamData.constant("")

  defp to_append_bounded(_metadata, _last_cp, _pad_ctx, 0), do: StreamData.constant("")

  defp to_append_bounded(%Metadata{end_optional_newline?: true}, last_cp, pad_ctx, max) do
    valid =
      pad_ctx
      |> safe_append_breaks(last_cp)
      |> Enum.filter(&(String.length(&1) <= max))

    StreamData.member_of(["" | valid])
  end

  defp to_append_bounded(%Metadata{line_end?: true}, last_cp, pad_ctx, max) do
    case safe_append_breaks(pad_ctx, last_cp) do
      [] ->
        StreamData.constant("")

      breaks ->
        br_gen = StreamData.member_of(breaks)

        StreamData.one_of([
          StreamData.constant(""),
          StreamData.tuple({br_gen, universe_string(pad_ctx, max_length: max - 1)})
          |> StreamData.map(fn {br, suffix} -> br <> suffix end)
        ])
    end
  end

  defp to_append_bounded(%Metadata{end_boundary: nil}, last_cp, pad_ctx, max) do
    safe_unanchored_suffix(universe_string(pad_ctx, max_length: max), last_cp, pad_ctx)
  end

  defp to_append_bounded(%Metadata{end_boundary: boundary}, last_cp, pad_ctx, max) do
    boundary_suffix_gen(boundary, last_cp, pad_ctx, max)
  end

  defp safe_unanchored_suffix(gen, ?\r, pad_ctx) do
    if pad_ctx.opts[:newline] in [:crlf, :anycrlf, :any] do
      StreamData.map(gen, &String.trim_leading(&1, "\n"))
    else
      gen
    end
  end

  defp safe_unanchored_suffix(gen, _last_cp, _pad_ctx), do: gen

  # In :anycrlf/:any modes, \r\n is an atomic newline: avoid joining a bare \r prefix with a
  # leading \n (or a trailing \r with a bare \n suffix), which would invalidate ^ / $.
  defp safe_prepend_breaks(pad_ctx, ?\n) do
    if pad_ctx.opts[:newline] in [:anycrlf, :any] do
      Enum.reject(pad_ctx.line_breaks, &(&1 == "\r"))
    else
      pad_ctx.line_breaks
    end
  end

  defp safe_prepend_breaks(pad_ctx, _first_cp), do: pad_ctx.line_breaks

  defp safe_append_breaks(pad_ctx, ?\r) do
    if pad_ctx.opts[:newline] in [:anycrlf, :any] do
      Enum.reject(pad_ctx.line_breaks, &(&1 == "\n"))
    else
      pad_ctx.line_breaks
    end
  end

  defp safe_append_breaks(pad_ctx, _last_cp), do: pad_ctx.line_breaks

  # Boundary-aware prefix/suffix helpers

  defp boundary_prefix_gen(_boundary, nil, pad_ctx, nil), do: universe_string(pad_ctx)

  defp boundary_prefix_gen(_boundary, nil, pad_ctx, max),
    do: universe_string(pad_ctx, max_length: max)

  defp boundary_prefix_gen(boundary, first_cp, pad_ctx, max) do
    is_w? = IntervalSet.member?(pad_ctx.word_raw, first_cp)

    need_word? =
      (boundary == :word_boundary and not is_w?) or
        (boundary == :non_word_boundary and is_w?)

    adj_gen = if(need_word?, do: pad_ctx.word_gen, else: pad_ctx.non_word_gen)

    case {need_word?, adj_gen} do
      {true, nil} ->
        raise ArgumentError, "word boundary cannot be satisfied in active alphabet"

      {false, nil} ->
        StreamData.constant("")

      {true, gen} ->
        pad_prefix(pad_ctx, gen, max)

      {false, gen} ->
        prefix_gen = optional_boundary_prefix(pad_ctx, gen, max, first_cp)
        StreamData.one_of([StreamData.constant(""), prefix_gen])
    end
  end

  defp optional_boundary_prefix(pad_ctx, gen, max, ?\n) do
    if pad_ctx.opts[:newline] in [:crlf, :anycrlf, :any] do
      StreamData.map(pad_prefix(pad_ctx, gen, max), fn pre ->
        if String.ends_with?(pre, "\r"), do: "", else: pre
      end)
    else
      pad_prefix(pad_ctx, gen, max)
    end
  end

  defp optional_boundary_prefix(pad_ctx, gen, max, _first_cp), do: pad_prefix(pad_ctx, gen, max)

  defp boundary_suffix_gen(_boundary, nil, pad_ctx, nil), do: universe_string(pad_ctx)

  defp boundary_suffix_gen(_boundary, nil, pad_ctx, max),
    do: universe_string(pad_ctx, max_length: max)

  defp boundary_suffix_gen(boundary, last_cp, pad_ctx, max) do
    is_w? = IntervalSet.member?(pad_ctx.word_raw, last_cp)

    need_word? =
      (boundary == :word_boundary and not is_w?) or
        (boundary == :non_word_boundary and is_w?)

    adj_gen = if(need_word?, do: pad_ctx.word_gen, else: pad_ctx.non_word_gen)

    case {need_word?, adj_gen} do
      {true, nil} ->
        raise ArgumentError, "word boundary cannot be satisfied in active alphabet"

      {false, nil} ->
        StreamData.constant("")

      {true, gen} ->
        pad_suffix(pad_ctx, gen, max)

      {false, gen} ->
        StreamData.one_of([StreamData.constant(""), pad_suffix(pad_ctx, gen, max)])
    end
  end

  defp pad_prefix(pad_ctx, adj_gen, nil) do
    StreamData.tuple({universe_string(pad_ctx), adj_gen})
    |> StreamData.map(fn {pre, ch} -> pre <> <<ch::utf8>> end)
  end

  defp pad_prefix(pad_ctx, adj_gen, max) do
    StreamData.tuple({universe_string(pad_ctx, max_length: max - 1), adj_gen})
    |> StreamData.map(fn {pre, ch} -> pre <> <<ch::utf8>> end)
  end

  defp pad_suffix(pad_ctx, adj_gen, nil) do
    StreamData.tuple({adj_gen, universe_string(pad_ctx)})
    |> StreamData.map(fn {ch, suf} -> <<ch::utf8>> <> suf end)
  end

  defp pad_suffix(pad_ctx, adj_gen, max) do
    StreamData.tuple({adj_gen, universe_string(pad_ctx, max_length: max - 1)})
    |> StreamData.map(fn {ch, suf} -> <<ch::utf8>> <> suf end)
  end

  # Extended mode stripping (supports /x, (?x), (?-x), (?x:...), (?-x:...), and newline modes)

  defp maybe_remove_extended(pattern, options) do
    initial_ext? = :extended in options[:regex_opts]

    if initial_ext? or (String.contains?(pattern, "(?") and String.contains?(pattern, "x")) do
      remove_extended(pattern, initial_ext?, options[:newline])
    else
      pattern
    end
  end

  @doc false
  def remove_extended(pattern, initial_ext? \\ true, newline_mode \\ :lf)
      when is_binary(pattern) do
    pattern
    |> strip_ext(:normal, initial_ext?, [], newline_mode, [])
    |> IO.iodata_to_binary()
  end

  defp strip_ext(<<>>, _state, _ext?, _stack, _nl, acc), do: Enum.reverse(acc)

  # Inline comment (?#...) — keep verbatim until closing ')'
  defp strip_ext(<<?), rest::binary>>, :inline_comment, ext?, stack, nl, acc) do
    strip_ext(rest, :normal, ext?, stack, nl, [?) | acc])
  end

  defp strip_ext(<<chr, rest::binary>>, :inline_comment, ext?, stack, nl, acc) do
    strip_ext(rest, :inline_comment, ext?, stack, nl, [chr | acc])
  end

  # Line comment #...<newline> — discard until active newline sequence
  defp strip_ext(bin, :comment, ext?, stack, nl, acc) do
    case consume_comment_newline(bin, nl) do
      {:newline, rest} ->
        strip_ext(rest, :normal, ext?, stack, nl, acc)

      :not_newline ->
        <<_, rest::binary>> = bin
        strip_ext(rest, :comment, ext?, stack, nl, acc)
    end
  end

  # Quoted literal \Q...\E
  defp strip_ext(<<?\\, ?E, rest::binary>>, {:quoted, return_state}, ext?, stack, nl, acc) do
    strip_ext(rest, return_state, ext?, stack, nl, [?E, ?\\ | acc])
  end

  defp strip_ext(<<chr, rest::binary>>, {:quoted, :class_start}, ext?, stack, nl, acc) do
    strip_ext(rest, {:quoted, :class}, ext?, stack, nl, [chr | acc])
  end

  defp strip_ext(<<chr, rest::binary>>, {:quoted, return_state}, ext?, stack, nl, acc) do
    strip_ext(rest, {:quoted, return_state}, ext?, stack, nl, [chr | acc])
  end

  # Inside character class [...]
  defp strip_ext(<<?\\, ?Q, rest::binary>>, state, ext?, stack, nl, acc)
       when state in [:class_start, :class] do
    strip_ext(rest, {:quoted, state}, ext?, stack, nl, [?Q, ?\\ | acc])
  end

  defp strip_ext(<<?\\, ?E, rest::binary>>, :class_start, ext?, stack, nl, acc) do
    strip_ext(rest, :class_start, ext?, stack, nl, [?E, ?\\ | acc])
  end

  defp strip_ext(<<?\\, chr, rest::binary>>, state, ext?, stack, nl, acc)
       when state in [:class_start, :class] do
    strip_ext(rest, :class, ext?, stack, nl, [chr, ?\\ | acc])
  end

  defp strip_ext(<<?[, ?:, rest::binary>>, state, ext?, stack, nl, acc)
       when state in [:class_start, :class] do
    case consume_ext_posix(rest, [?:, ?[]) do
      {:ok, posix_acc, remaining} ->
        strip_ext(remaining, :class, ext?, stack, nl, posix_acc ++ acc)

      :error ->
        strip_ext(rest, :class, ext?, stack, nl, [?:, ?[ | acc])
    end
  end

  defp strip_ext(<<?], rest::binary>>, :class_start, ext?, stack, nl, acc) do
    strip_ext(rest, :class, ext?, stack, nl, [?] | acc])
  end

  defp strip_ext(<<?], rest::binary>>, :class, ext?, stack, nl, acc) do
    strip_ext(rest, :normal, ext?, stack, nl, [?] | acc])
  end

  defp strip_ext(<<chr, rest::binary>>, state, ext?, stack, nl, acc)
       when state in [:class_start, :class] do
    strip_ext(rest, :class, ext?, stack, nl, [chr | acc])
  end

  # Normal state
  defp strip_ext(<<?\\, ?Q, rest::binary>>, :normal, ext?, stack, nl, acc) do
    strip_ext(rest, {:quoted, :normal}, ext?, stack, nl, [?Q, ?\\ | acc])
  end

  defp strip_ext(<<?\\, ?#, rest::binary>>, :normal, true, stack, nl, acc) do
    strip_ext(rest, :normal, true, stack, nl, [?# | acc])
  end

  defp strip_ext(<<?\\, ws, rest::binary>>, :normal, true, stack, nl, acc)
       when ws in @whitespace do
    strip_ext(rest, :normal, true, stack, nl, [ws | acc])
  end

  defp strip_ext(<<?\\, chr, rest::binary>>, :normal, ext?, stack, nl, acc) do
    strip_ext(rest, :normal, ext?, stack, nl, [chr, ?\\ | acc])
  end

  defp strip_ext("(?#" <> rest, :normal, ext?, stack, nl, acc) do
    strip_ext(rest, :inline_comment, ext?, stack, nl, ["(?#" | acc])
  end

  defp strip_ext("(?" <> rest = bin, :normal, ext?, stack, nl, acc) do
    case parse_ext_flag_group(rest, ext?) do
      {:standalone, new_ext?, raw_prefix, remaining} ->
        strip_ext(remaining, :normal, new_ext?, stack, nl, [raw_prefix | acc])

      {:scoped, new_ext?, raw_prefix, remaining} ->
        strip_ext(remaining, :normal, new_ext?, [ext? | stack], nl, [raw_prefix | acc])

      :other ->
        <<?(, tail::binary>> = bin
        strip_ext(tail, :normal, ext?, [ext? | stack], nl, [?( | acc])
    end
  end

  defp strip_ext(<<?(, rest::binary>>, :normal, ext?, stack, nl, acc) do
    strip_ext(rest, :normal, ext?, [ext? | stack], nl, [?( | acc])
  end

  defp strip_ext(<<?), rest::binary>>, :normal, ext?, stack, nl, acc) do
    {prev_ext?, rest_stack} = pop_ext_stack(stack, ext?)
    strip_ext(rest, :normal, prev_ext?, rest_stack, nl, [?) | acc])
  end

  defp strip_ext("[^" <> rest, :normal, ext?, stack, nl, acc) do
    strip_ext(rest, :class_start, ext?, stack, nl, ["[^" | acc])
  end

  defp strip_ext(<<?[, rest::binary>>, :normal, ext?, stack, nl, acc) do
    strip_ext(rest, :class_start, ext?, stack, nl, [?[ | acc])
  end

  defp strip_ext(<<?#, rest::binary>>, :normal, true, stack, nl, acc) do
    strip_ext(rest, :comment, true, stack, nl, acc)
  end

  defp strip_ext(<<char, rest::binary>>, :normal, true, stack, nl, acc)
       when char in @whitespace do
    strip_ext(rest, :normal, true, stack, nl, acc)
  end

  defp strip_ext(<<chr, rest::binary>>, :normal, ext?, stack, nl, acc) do
    strip_ext(rest, :normal, ext?, stack, nl, [chr | acc])
  end

  defp pop_ext_stack([prev | rest], _cur), do: {prev, rest}
  defp pop_ext_stack([], cur), do: {cur, []}

  defp parse_ext_flag_group(rest, cur_ext?) do
    parse_ext_flags_scan(rest, false, cur_ext?, [??, ?(], false)
  end

  defp parse_ext_flags_scan(<<?^, rest::binary>>, false, _ext?, acc, false) do
    parse_ext_flags_scan(rest, false, false, [?^ | acc], true)
  end

  defp parse_ext_flags_scan(<<c, rest::binary>>, false, ext?, acc, _saw?) when c in ~c"imsxU" do
    new_ext? = if(c == ?x, do: true, else: ext?)
    parse_ext_flags_scan(rest, false, new_ext?, [c | acc], true)
  end

  defp parse_ext_flags_scan(<<?-, rest::binary>>, false, ext?, acc, saw?) do
    parse_ext_flags_scan(rest, true, ext?, [?- | acc], saw?)
  end

  defp parse_ext_flags_scan(<<c, rest::binary>>, true, ext?, acc, _saw?) when c in ~c"imsxU" do
    new_ext? = if(c == ?x, do: false, else: ext?)
    parse_ext_flags_scan(rest, true, new_ext?, [c | acc], true)
  end

  defp parse_ext_flags_scan(<<?), rest::binary>>, _in_off?, ext?, acc, true) do
    {:standalone, ext?, acc |> Enum.reverse([?)]) |> IO.iodata_to_binary(), rest}
  end

  defp parse_ext_flags_scan(<<?:, rest::binary>>, _in_off?, ext?, acc, true) do
    {:scoped, ext?, acc |> Enum.reverse([?:]) |> IO.iodata_to_binary(), rest}
  end

  defp parse_ext_flags_scan(_, _, _, _, _), do: :other

  defp consume_comment_newline(<<?\r, ?\n, rest::binary>>, nl)
       when nl in [:crlf, :anycrlf, :any],
       do: {:newline, rest}

  defp consume_comment_newline(<<?\n, rest::binary>>, nl)
       when nl in [:lf, :anycrlf, :any, :nul],
       do: {:newline, rest}

  defp consume_comment_newline(<<?\r, rest::binary>>, nl)
       when nl in [:cr, :anycrlf, :any],
       do: {:newline, rest}

  defp consume_comment_newline(<<c, rest::binary>>, :any) when c in [?\v, ?\f],
    do: {:newline, rest}

  defp consume_comment_newline(<<0, rest::binary>>, :nul), do: {:newline, rest}
  defp consume_comment_newline(_bin, _nl), do: :not_newline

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

  # Universe string generator (uses precomputed IntervalSet generator from pad_ctx)

  defp universe_string(pad_ctx, list_opts \\ []) do
    pad_ctx.univ_char_gen
    |> StreamData.list_of(list_opts)
    |> StreamData.map(&to_string/1)
  end

  defp to_list(c) when is_list(c), do: c
  defp to_list(c) when is_integer(c) or is_atom(c), do: [c]

  defp to_string_and_metadata(output, options) do
    flat = output |> to_list() |> List.flatten()
    {starts, no_start} = Enum.split_while(flat, &(&1 in @all_edge_markers))
    {ends, no_end} = no_start |> Enum.reverse() |> Enum.split_while(&(&1 in @all_edge_markers))
    codepoints = no_end |> Enum.reverse() |> Enum.filter(&is_integer/1)

    {start_delims, start_wb} = extract_edge_markers(starts)
    {end_delims, end_wb} = extract_edge_markers(ends)

    meta = build_metadata_from_resolved(start_delims ++ end_delims, start_wb, end_wb, options)
    {to_string(codepoints), meta}
  end

  defp extract_edge_markers(markers) do
    wb = Enum.find(markers, &(&1 in @boundaries))
    delims = Enum.reject(markers, &(&1 in @boundaries))
    {delims, wb}
  end

  defp build_metadata_from_resolved(delims, start_wb, end_wb, options) do
    # Normalize :multiline_start/:multiline_end emitted by inline (?m) flags
    has_ml_start? = :multiline_start in delims
    has_ml_end? = :multiline_end in delims

    normalized =
      Enum.map(delims, fn
        :multiline_start -> :line_start
        :multiline_end -> :line_end
        other -> other
      end)

    regex_opts =
      if has_ml_start? or has_ml_end? do
        Enum.uniq([:multiline | options[:regex_opts]])
      else
        options[:regex_opts]
      end

    Metadata.new(normalized, regex_opts,
      fullmatch?: options[:fullmatch?],
      start_boundary: start_wb,
      end_boundary: end_wb
    )
  end

  defp split_tokens(tokens) when is_list(tokens) do
    {non_tokens, tokens} = Enum.split_with(tokens, &match?({:non_token, _}, &1))
    {Enum.map(non_tokens, fn {:non_token, val} -> val end), tokens}
  end

  defp filter_if_needed(gen, non_tokens, force_filter?, regex, source, stripped_source, options) do
    supported_zwa = [:negative_lookahead, :negative_lookbehind]

    if force_filter? or Enum.any?(supported_zwa, &(&1 in non_tokens)) do
      match_regex = build_filter_regex(regex, source, stripped_source, options)
      StreamData.filter(gen, fn str -> Regex.match?(match_regex, str) end)
    else
      gen
    end
  end

  defp build_filter_regex(regex, source, stripped_source, options) do
    if options[:fullmatch?] do
      verb_len = byte_size(source) - byte_size(stripped_source)
      raw_verbs = binary_part(source, 0, verb_len)
      full_source = raw_verbs <> "\\A(?:" <> stripped_source <> ")\\z"

      case Regex.compile(full_source, Regex.opts(regex)) do
        {:ok, compiled} -> compiled
        {:error, _} -> regex
      end
    else
      regex
    end
  end

  defp filter_length(gen, nil), do: gen

  defp filter_length(gen, max_length) do
    StreamData.filter(gen, fn string -> String.length(string) <= max_length end)
  end
end
