defmodule MoreStreamData.RegexGen.Automaton do
  @moduledoc false

  alias MoreStreamData.RegexGen.{CharClass, IntervalSet}

  @max_dfa_states 4_096
  @max_repeat_unroll 200
  @max_union_expand 32

  @bos_in {true, false, true, false}
  @eos_out {true, false, true, false}
  @empty_flags %{wb?: false, bol?: false, eol?: false, bos?: false, eos?: false, ms?: false}

  @type b_in :: {boolean(), boolean(), boolean(), boolean()}
  @type b_out :: {boolean(), boolean(), boolean(), boolean()}
  @type dfa :: %{
          start: non_neg_integer(),
          accepts: MapSet.t(non_neg_integer()),
          transitions: %{non_neg_integer() => [{non_neg_integer(), non_neg_integer()}]},
          minterms: tuple(),
          min_dist: %{non_neg_integer() => non_neg_integer()},
          state_meta: %{non_neg_integer() => tuple()}
        }

  @doc """
  Compiles an AST (supporting positive lookahead, positive lookbehind, word boundaries,
  and internal anchors) into a pruned symbolic DFA over disjoint `IntervalSet` minterms.

  Returns:
  - `{:ok, dfa}` when satisfiable and within state limits
  - `{:error, :unsatisfiable}` when the language is statically empty
  - `{:error, :too_complex}` when the AST uses non-regular constructs or exceeds state limits
  """
  @spec compile(term(), Keyword.t(), boolean(), boolean()) ::
          {:ok, dfa()} | {:error, :unsatisfiable | :too_complex}
  def compile(ast, opts, anchored_start?, anchored_end?) do
    if has_backref?(ast) do
      {:error, :too_complex}
    else
      univ = CharClass.universe(opts)

      scope = %{
        anc_s: anchored_start?,
        anc_e: anchored_end?,
        b_in: @bos_in,
        b_out: @eos_out,
        track: @empty_flags
      }

      with {:ok, ast} <- prepare_ast(ast, opts),
           {:ok, raw_minterms} <- collect_minterms(ast, opts, univ),
           minterms = List.to_tuple(raw_minterms),
           ctx = build_ctx(opts, univ, minterms),
           {:ok, dfa} <- compile_ast(ast, opts, scope, ctx) do
        prune_dfa(dfa)
      end
    end
  end

  @doc """
  Returns the minimum string length accepted by a pruned DFA.
  """
  @spec min_length(dfa()) :: non_neg_integer()
  def min_length(%{start: start, min_dist: min_dist}), do: Map.fetch!(min_dist, start)

  @doc """
  Converts a pruned symbolic DFA into a `StreamData` generator emitting lists of codepoints.
  """
  @spec to_stream_data(dfa(), non_neg_integer() | nil) :: StreamData.t([non_neg_integer()])
  def to_stream_data(dfa, max_length) do
    min_len = min_length(dfa)

    if not is_nil(max_length) and min_len > max_length do
      raise ArgumentError,
            "max_length=#{max_length} but regex requires at least #{min_len} characters"
    end

    minterm_gens =
      dfa.minterms
      |> Tuple.to_list()
      |> Enum.map(&IntervalSet.to_stream_data/1)
      |> List.to_tuple()

    StreamData.sized(fn size ->
      budget = if(is_nil(max_length), do: min_len + size, else: max_length)
      walk_dfa(dfa, minterm_gens, dfa.start, budget, [])
    end)
  end

  defp walk_dfa(dfa, minterm_gens, state, budget, acc) do
    accepting? = MapSet.member?(dfa.accepts, state)

    valid_edges =
      dfa.transitions
      |> Map.get(state, [])
      |> Enum.filter(fn {_m_idx, next_s} ->
        Map.fetch!(dfa.min_dist, next_s) <= budget - 1
      end)

    cond do
      valid_edges == [] or budget <= 0 ->
        StreamData.constant(Enum.reverse(acc))

      accepting? ->
        stop_gen = StreamData.constant(Enum.reverse(acc))
        step_gen = choose_edge(dfa, minterm_gens, valid_edges, budget, acc)
        StreamData.frequency([{1, stop_gen}, {3, step_gen}])

      true ->
        choose_edge(dfa, minterm_gens, valid_edges, budget, acc)
    end
  end

  defp choose_edge(dfa, minterm_gens, valid_edges, budget, acc) do
    valid_edges
    |> Enum.map(fn {m_idx, next_s} ->
      char_gen = elem(minterm_gens, m_idx)

      StreamData.bind(char_gen, fn cp ->
        walk_dfa(dfa, minterm_gens, next_s, budget - 1, [cp | acc])
      end)
    end)
    |> StreamData.one_of()
  end

  # AST preparation: desugar (*CRLF) $, desugar \Z, strip no-op captures,
  # push scoped_flags down into concat/lookarounds, hoist & commute lookarounds
  # (placing lookbehinds before lookaheads at the same position), and distribute
  # lookaround-bearing unions across concatenations.

  defp prepare_ast(ast, opts) do
    ast
    |> desugar_special_anchors(opts)
    |> normalize_scoped_and_captures()
    |> expand_nullable_between_lookarounds()
    |> hoist_and_commute_lookarounds()
    |> distribute_lookaround_unions()
    |> case do
      {:ok, expanded} ->
        {:ok, expanded |> normalize_scoped_and_captures() |> hoist_and_commute_lookarounds()}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # In patterns like (?=a)(?:a)?(?<=b) or (?=a)a*(?<=b), splitting a nullable quantifier into
  # (:empty | non-empty) between a lookahead and a lookbehind exposes (?=a)(?<=b) === (?<=b)(?=a).
  defp expand_nullable_between_lookarounds({:concat, parts}) do
    if Enum.any?(parts, &match?({:lookahead, _, _}, &1)) and
         Enum.any?(parts, &match?({:lookbehind, _, _}, &1)) do
      {:concat, Enum.map(parts, &split_nullable_part/1)}
    else
      {:concat, Enum.map(parts, &expand_nullable_between_lookarounds/1)}
    end
  end

  defp expand_nullable_between_lookarounds({:union, branches}),
    do: {:union, Enum.map(branches, &expand_nullable_between_lookarounds/1)}

  defp expand_nullable_between_lookarounds({:quantifier, q, m, sub}),
    do: {:quantifier, q, m, expand_nullable_between_lookarounds(sub)}

  defp expand_nullable_between_lookarounds({:scoped_flags, on, off, sub}),
    do: {:scoped_flags, on, off, expand_nullable_between_lookarounds(sub)}

  defp expand_nullable_between_lookarounds({:lookahead, k, sub}),
    do: {:lookahead, k, expand_nullable_between_lookarounds(sub)}

  defp expand_nullable_between_lookarounds({:lookbehind, k, sub}),
    do: {:lookbehind, k, expand_nullable_between_lookarounds(sub)}

  defp expand_nullable_between_lookarounds(other), do: other

  defp split_nullable_part({:quantifier, :question, _mode, sub}),
    do: {:union, [:empty, expand_nullable_between_lookarounds(sub)]}

  defp split_nullable_part({:quantifier, :star, mode, sub}),
    do: {:union, [:empty, {:quantifier, :plus, mode, expand_nullable_between_lookarounds(sub)}]}

  defp split_nullable_part({:quantifier, {0, 0}, _mode, _sub}), do: :empty

  defp split_nullable_part({:quantifier, {0, nil}, mode, sub}),
    do: {:union, [:empty, {:quantifier, :plus, mode, expand_nullable_between_lookarounds(sub)}]}

  defp split_nullable_part({:quantifier, {0, n}, mode, sub}) when is_integer(n) and n > 0,
    do: {:union, [:empty, {:quantifier, {1, n}, mode, expand_nullable_between_lookarounds(sub)}]}

  defp split_nullable_part(other), do: expand_nullable_between_lookarounds(other)

  defp normalize_scoped_and_captures({:capture, _idx, sub}),
    do: normalize_scoped_and_captures(sub)

  defp normalize_scoped_and_captures({:scoped_flags, on, off, sub}) do
    case normalize_scoped_and_captures(sub) do
      :empty ->
        :empty

      {:concat, parts} ->
        parts
        |> Enum.map(&normalize_scoped_and_captures({:scoped_flags, on, off, &1}))
        |> flatten_concat_parts()

      {:lookahead, k, inner} ->
        {:lookahead, k, normalize_scoped_and_captures({:scoped_flags, on, off, inner})}

      {:lookbehind, k, inner} ->
        {:lookbehind, k, normalize_scoped_and_captures({:scoped_flags, on, off, inner})}

      other ->
        {:scoped_flags, on, off, other}
    end
  end

  defp normalize_scoped_and_captures({:concat, parts}) do
    parts
    |> Enum.map(&normalize_scoped_and_captures/1)
    |> flatten_concat_parts()
  end

  defp normalize_scoped_and_captures({:union, branches}),
    do: {:union, Enum.map(branches, &normalize_scoped_and_captures/1)}

  defp normalize_scoped_and_captures({:quantifier, q, m, sub}),
    do: {:quantifier, q, m, normalize_scoped_and_captures(sub)}

  defp normalize_scoped_and_captures({:lookahead, k, sub}),
    do: {:lookahead, k, normalize_scoped_and_captures(sub)}

  defp normalize_scoped_and_captures({:lookbehind, k, sub}),
    do: {:lookbehind, k, normalize_scoped_and_captures(sub)}

  defp normalize_scoped_and_captures(other), do: other

  defp hoist_and_commute_lookarounds(ast) do
    next = ast |> hoist_lookarounds() |> commute_adjacent_lookarounds()
    if next == ast, do: ast, else: hoist_and_commute_lookarounds(next)
  end

  # At any position in a concat, zero-width (?=A)(?<=B) === (?<=B)(?=A).
  # Ordering lookbehinds before lookaheads ensures lookbehinds constrain the left side
  # before lookaheads split and constrain the right side.
  defp commute_adjacent_lookarounds({:concat, parts}) do
    parts
    |> Enum.map(&commute_adjacent_lookarounds/1)
    |> reorder_lookaround_runs([])
    |> rebuild_concat_ast()
  end

  defp commute_adjacent_lookarounds({:union, branches}),
    do: {:union, Enum.map(branches, &commute_adjacent_lookarounds/1)}

  defp commute_adjacent_lookarounds({:quantifier, q, m, sub}),
    do: {:quantifier, q, m, commute_adjacent_lookarounds(sub)}

  defp commute_adjacent_lookarounds({:scoped_flags, on, off, sub}),
    do: {:scoped_flags, on, off, commute_adjacent_lookarounds(sub)}

  defp commute_adjacent_lookarounds({:lookahead, k, sub}),
    do: {:lookahead, k, commute_adjacent_lookarounds(sub)}

  defp commute_adjacent_lookarounds({:lookbehind, k, sub}),
    do: {:lookbehind, k, commute_adjacent_lookarounds(sub)}

  defp commute_adjacent_lookarounds(other), do: other

  defp reorder_lookaround_runs([], acc), do: Enum.reverse(acc)

  defp reorder_lookaround_runs(parts, acc) do
    case Enum.split_while(parts, &lookaround_node?/1) do
      {[], [head | rest]} ->
        reorder_lookaround_runs(rest, [head | acc])

      {run, rest} ->
        {lbs, las} = Enum.split_with(run, &match?({:lookbehind, _, _}, &1))
        reorder_lookaround_runs(rest, Enum.reverse(lbs ++ las) ++ acc)
    end
  end

  defp desugar_special_anchors(:line_end, opts) do
    if Keyword.get(opts, :newline, :lf) == :crlf and :multiline in opts[:regex_opts] do
      {:lookahead, :positive, {:union, [:string_end, {:literal, [?\r, ?\n]}]}}
    else
      :line_end
    end
  end

  defp desugar_special_anchors(:string_end_or_newline, opts) do
    newlines =
      opts
      |> CharClass.line_breaks()
      |> Enum.map(&{:literal, String.to_charlist(&1)})

    sub =
      case newlines do
        [] -> :string_end
        many -> {:concat, [{:union, [:empty | many]}, :string_end]}
      end

    {:lookahead, :positive, sub}
  end

  defp desugar_special_anchors(:generic_newline, opts) do
    breaks = CharClass.generic_newlines(opts)
    non_lf_set = IntervalSet.difference(CharClass.universe(opts), [{?\n, ?\n}])

    not_lf_la =
      if IntervalSet.empty?(non_lf_set) do
        {:lookahead, :positive, :string_end}
      else
        non_lf = {:character_class, :negative, [{:literal, ?\n}]}
        {:lookahead, :positive, {:union, [:string_end, non_lf]}}
      end

    branches =
      Enum.map(breaks, fn
        "\r" ->
          # In PCRE2, \R is atomic on \r\n, so bare \r only matches when not followed by \n
          {:concat, [{:literal, [?\r]}, not_lf_la]}

        other ->
          {:literal, String.to_charlist(other)}
      end)

    case branches do
      [single] -> single
      many -> {:union, many}
    end
  end

  defp desugar_special_anchors({:concat, parts}, opts),
    do: {:concat, Enum.map(parts, &desugar_special_anchors(&1, opts))}

  defp desugar_special_anchors({:union, branches}, opts),
    do: {:union, Enum.map(branches, &desugar_special_anchors(&1, opts))}

  defp desugar_special_anchors({:quantifier, q, m, sub}, opts),
    do: {:quantifier, q, m, desugar_special_anchors(sub, opts)}

  defp desugar_special_anchors({:capture, idx, sub}, opts),
    do: {:capture, idx, desugar_special_anchors(sub, opts)}

  defp desugar_special_anchors({:scoped_flags, on, off, sub}, opts) do
    {:scoped_flags, on, off, desugar_special_anchors(sub, CharClass.apply_flags(opts, on, off))}
  end

  defp desugar_special_anchors({:lookahead, kind, sub}, opts),
    do: {:lookahead, kind, desugar_special_anchors(sub, opts)}

  defp desugar_special_anchors({:lookbehind, kind, sub}, opts),
    do: {:lookbehind, kind, desugar_special_anchors(sub, opts)}

  defp desugar_special_anchors(other, _opts), do: other

  # Algebraic equivalences at a split point:
  #   (?<=B · (?=LA))  ===  (?<=B) · (?=LA)
  #   (?=(?<=LB) · A)  ===  (?<=LB) · (?=A)
  defp hoist_lookarounds({:lookbehind, :positive, sub}) do
    sub = hoist_lookarounds(sub)
    {core, hoisted_las} = peel_trailing_lookaheads(sub)

    case hoisted_las do
      [] ->
        {:lookbehind, :positive, core}

      las ->
        lb_part = if(core == :empty, do: [], else: [{:lookbehind, :positive, core}])
        rebuild_concat_ast(lb_part ++ las)
    end
  end

  defp hoist_lookarounds({:lookahead, :positive, sub}) do
    sub = hoist_lookarounds(sub)
    {hoisted_lbs, core} = peel_leading_lookbehinds(sub)

    case hoisted_lbs do
      [] ->
        {:lookahead, :positive, core}

      lbs ->
        la_part = if(core == :empty, do: [], else: [{:lookahead, :positive, core}])
        rebuild_concat_ast(lbs ++ la_part)
    end
  end

  defp hoist_lookarounds({:concat, parts}) do
    parts
    |> Enum.flat_map(fn p ->
      case hoist_lookarounds(p) do
        {:concat, inner} -> inner
        :empty -> []
        other -> [other]
      end
    end)
    |> rebuild_concat_ast()
  end

  defp hoist_lookarounds({:union, branches}),
    do: {:union, Enum.map(branches, &hoist_lookarounds/1)}

  defp hoist_lookarounds({:quantifier, q, m, sub}),
    do: {:quantifier, q, m, hoist_lookarounds(sub)}

  defp hoist_lookarounds({:capture, idx, sub}), do: {:capture, idx, hoist_lookarounds(sub)}

  defp hoist_lookarounds({:scoped_flags, on, off, sub}),
    do: {:scoped_flags, on, off, hoist_lookarounds(sub)}

  defp hoist_lookarounds(other), do: other

  defp peel_trailing_lookaheads({:lookahead, :positive, _} = la), do: {:empty, [la]}

  defp peel_trailing_lookaheads({:capture, idx, sub}) do
    {core, las} = peel_trailing_lookaheads(sub)
    core = if(core == :empty, do: :empty, else: {:capture, idx, core})
    {core, las}
  end

  defp peel_trailing_lookaheads({:scoped_flags, on, off, sub}) do
    {core, las} = peel_trailing_lookaheads(sub)
    core = if(core == :empty, do: :empty, else: {:scoped_flags, on, off, core})
    wrapped_las = Enum.map(las, &{:scoped_flags, on, off, &1})
    {core, wrapped_las}
  end

  defp peel_trailing_lookaheads({:concat, parts}) do
    {las_rev, core_rev} =
      parts
      |> Enum.reverse()
      |> Enum.split_while(&match?({:lookahead, :positive, _}, &1))

    {core_tail, extra_las} =
      case core_rev do
        [last | init_rev] ->
          {c, ls} = peel_trailing_lookaheads(last)
          next_rev = if(c == :empty, do: init_rev, else: [c | init_rev])
          {Enum.reverse(next_rev), ls}

        [] ->
          {[], []}
      end

    {rebuild_concat_ast(core_tail), extra_las ++ Enum.reverse(las_rev)}
  end

  defp peel_trailing_lookaheads(other), do: {other, []}

  defp peel_leading_lookbehinds({:lookbehind, :positive, _} = lb), do: {[lb], :empty}

  defp peel_leading_lookbehinds({:capture, idx, sub}) do
    {lbs, core} = peel_leading_lookbehinds(sub)
    core = if(core == :empty, do: :empty, else: {:capture, idx, core})
    {lbs, core}
  end

  defp peel_leading_lookbehinds({:scoped_flags, on, off, sub}) do
    {lbs, core} = peel_leading_lookbehinds(sub)
    core = if(core == :empty, do: :empty, else: {:scoped_flags, on, off, core})
    wrapped_lbs = Enum.map(lbs, &{:scoped_flags, on, off, &1})
    {wrapped_lbs, core}
  end

  defp peel_leading_lookbehinds({:concat, parts}) do
    {lbs, rest} = Enum.split_while(parts, &match?({:lookbehind, :positive, _}, &1))

    {extra_lbs, core_rest} =
      case rest do
        [first | tail] ->
          {ls, c} = peel_leading_lookbehinds(first)
          next = if(c == :empty, do: tail, else: [c | tail])
          {ls, next}

        [] ->
          {[], []}
      end

    {lbs ++ extra_lbs, rebuild_concat_ast(core_rest)}
  end

  defp peel_leading_lookbehinds(other), do: {[], other}

  defp distribute_lookaround_unions({:concat, parts}) do
    with {:ok, norm_parts} <- map_ok(parts, &distribute_lookaround_unions/1) do
      has_la_and_lb? =
        Enum.any?(norm_parts, &match?({:lookahead, _, _}, &1)) and
          Enum.any?(norm_parts, &match?({:lookbehind, _, _}, &1))

      expand_pred =
        if has_la_and_lb? do
          fn p -> union_with_lookaround?(p) or union_node?(p) end
        else
          &union_with_lookaround?/1
        end

      if Enum.any?(norm_parts, expand_pred) do
        expand_concat_unions(norm_parts, expand_pred)
      else
        {:ok, flatten_concat_parts(norm_parts)}
      end
    end
  end

  defp distribute_lookaround_unions({:union, branches}) do
    with {:ok, norm_branches} <- map_ok(branches, &distribute_lookaround_unions/1) do
      flat =
        Enum.flat_map(norm_branches, fn
          {:union, inner} -> inner
          other -> [other]
        end)

      {:ok, {:union, flat}}
    end
  end

  defp distribute_lookaround_unions({:quantifier, q, m, sub}) do
    with {:ok, norm_sub} <- distribute_lookaround_unions(sub) do
      {:ok, {:quantifier, q, m, norm_sub}}
    end
  end

  defp distribute_lookaround_unions({:capture, idx, sub}) do
    with {:ok, norm_sub} <- distribute_lookaround_unions(sub) do
      {:ok, {:capture, idx, norm_sub}}
    end
  end

  defp distribute_lookaround_unions({:scoped_flags, on, off, sub}) do
    with {:ok, norm_sub} <- distribute_lookaround_unions(sub) do
      case norm_sub do
        {:union, branches} ->
          if Enum.any?(branches, &has_lookaround?/1) do
            {:ok, {:union, Enum.map(branches, &{:scoped_flags, on, off, &1})}}
          else
            {:ok, {:scoped_flags, on, off, norm_sub}}
          end

        other ->
          {:ok, {:scoped_flags, on, off, other}}
      end
    end
  end

  defp distribute_lookaround_unions({:lookahead, k, sub}) do
    with {:ok, norm_sub} <- distribute_lookaround_unions(sub) do
      {:ok, {:lookahead, k, norm_sub}}
    end
  end

  defp distribute_lookaround_unions({:lookbehind, k, sub}) do
    with {:ok, norm_sub} <- distribute_lookaround_unions(sub) do
      {:ok, {:lookbehind, k, norm_sub}}
    end
  end

  defp distribute_lookaround_unions(other), do: {:ok, other}

  defp union_node?({:union, _}), do: true
  defp union_node?({:capture, _, sub}), do: union_node?(sub)
  defp union_node?({:scoped_flags, _, _, sub}), do: union_node?(sub)
  defp union_node?(_), do: false

  defp union_with_lookaround?({:union, branches}), do: Enum.any?(branches, &has_lookaround?/1)
  defp union_with_lookaround?({:capture, _, sub}), do: union_with_lookaround?(sub)
  defp union_with_lookaround?({:scoped_flags, _, _, sub}), do: union_with_lookaround?(sub)
  defp union_with_lookaround?(_), do: false

  defp unwrap_union_branches({:union, branches}), do: branches
  defp unwrap_union_branches({:capture, _, sub}), do: unwrap_union_branches(sub)

  defp unwrap_union_branches({:scoped_flags, on, off, sub}) do
    Enum.map(unwrap_union_branches(sub), &{:scoped_flags, on, off, &1})
  end

  defp expand_concat_unions(parts, expand_pred) do
    Enum.reduce_while(parts, {:ok, [[]]}, fn part, {:ok, combos} ->
      choices =
        if expand_pred.(part) do
          unwrap_union_branches(part)
        else
          [part]
        end

      if length(combos) * length(choices) > @max_union_expand do
        {:halt, {:error, :too_complex}}
      else
        next = for c <- combos, ch <- choices, do: [ch | c]
        {:cont, {:ok, next}}
      end
    end)
    |> case do
      {:error, reason} ->
        {:error, reason}

      {:ok, combos} ->
        branches = Enum.map(combos, fn rev -> rev |> Enum.reverse() |> flatten_concat_parts() end)

        case branches do
          [single] -> {:ok, single}
          many -> {:ok, {:union, many}}
        end
    end
  end

  defp flatten_concat_parts(parts) do
    parts
    |> Enum.flat_map(fn
      {:concat, inner} -> inner
      :empty -> []
      other -> [other]
    end)
    |> rebuild_concat_ast()
  end

  defp map_ok(list, fun) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, res} -> {:cont, {:ok, [res | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      {:error, reason} -> {:error, reason}
    end
  end

  # Minterm collection

  defp collect_minterms(ast, opts, univ) do
    newline = Keyword.get(opts, :newline, :lf)

    extra_crlf =
      if newline in [:crlf, :anycrlf, :any] do
        [
          IntervalSet.intersection([{?\r, ?\r}], univ),
          IntervalSet.intersection([{?\n, ?\n}], univ)
        ]
      else
        []
      end

    sets =
      [
        univ,
        CharClass.word_set_raw(opts) |> IntervalSet.intersection(univ),
        CharClass.newline_excluded(opts) |> IntervalSet.intersection(univ)
      ] ++ extra_crlf ++ collect_ast_sets(ast, opts)

    case IntervalSet.minterms(sets) do
      [] -> {:error, :unsatisfiable}
      minterms -> {:ok, minterms}
    end
  end

  defp collect_ast_sets(:empty, _opts), do: []
  defp collect_ast_sets(tok, opts) when is_atom(tok), do: collect_atom_sets(tok, opts)

  defp collect_ast_sets({:literal, cps}, opts) do
    Enum.map(cps, &CharClass.resolve({:literal, &1}, opts))
  end

  defp collect_ast_sets({:concat, parts}, opts),
    do: Enum.flat_map(parts, &collect_ast_sets(&1, opts))

  defp collect_ast_sets({:union, branches}, opts),
    do: Enum.flat_map(branches, &collect_ast_sets(&1, opts))

  defp collect_ast_sets({:quantifier, _, _, sub}, opts), do: collect_ast_sets(sub, opts)
  defp collect_ast_sets({:capture, _, sub}, opts), do: collect_ast_sets(sub, opts)

  defp collect_ast_sets({:scoped_flags, on, off, sub}, opts) do
    collect_ast_sets(sub, CharClass.apply_flags(opts, on, off))
  end

  defp collect_ast_sets({:lookahead, :positive, sub}, opts), do: collect_ast_sets(sub, opts)
  defp collect_ast_sets({:lookbehind, :positive, sub}, opts), do: collect_ast_sets(sub, opts)

  defp collect_ast_sets(node, opts), do: [CharClass.resolve(node, opts)]

  defp collect_atom_sets(:any_character, opts), do: [CharClass.resolve(:any_character, opts)]

  defp collect_atom_sets(:generic_newline, opts) do
    opts
    |> CharClass.generic_newlines()
    |> Enum.flat_map(&String.to_charlist/1)
    |> Enum.map(&IntervalSet.singleton/1)
  end

  defp collect_atom_sets(_other, _opts), do: []

  defp build_ctx(opts, univ, minterms) do
    word_raw = CharClass.word_set_raw(opts)
    nl_raw = CharClass.newline_excluded(opts)
    newline = Keyword.get(opts, :newline, :lf)
    count = tuple_size(minterms)

    rep_cps =
      for i <- 0..(count - 1) do
        [{lo, _} | _] = elem(minterms, i)
        lo
      end
      |> List.to_tuple()

    m_word =
      for(i <- 0..(count - 1), do: IntervalSet.member?(word_raw, elem(rep_cps, i)))
      |> List.to_tuple()

    m_nl =
      for(i <- 0..(count - 1), do: IntervalSet.member?(nl_raw, elem(rep_cps, i)))
      |> List.to_tuple()

    m_cr = for(i <- 0..(count - 1), do: elem(rep_cps, i) == ?\r) |> List.to_tuple()
    m_lf = for(i <- 0..(count - 1), do: elem(rep_cps, i) == ?\n) |> List.to_tuple()

    # Precompute unique {next_w, next_nl, next_lf} buckets for O(<=4) forward closure caching
    forward_buckets =
      0..(count - 1)
      |> Enum.group_by(fn i ->
        {elem(m_word, i), elem(m_nl, i), newline in [:crlf, :anycrlf, :any] and elem(m_lf, i)}
      end)
      |> Map.to_list()

    %{
      univ: univ,
      minterms: minterms,
      rep_cps: rep_cps,
      m_count: count,
      newline: newline,
      m_word: m_word,
      m_nl: m_nl,
      m_cr: m_cr,
      m_lf: m_lf,
      forward_buckets: forward_buckets
    }
  end

  # Recursive AST -> DFA compilation with exact boundary-context propagation

  defp compile_ast({:scoped_flags, on, off, sub}, opts, scope, ctx) do
    compile_ast(sub, CharClass.apply_flags(opts, on, off), scope, ctx)
  end

  defp compile_ast({:capture, _idx, sub}, opts, scope, ctx) do
    compile_ast(sub, opts, scope, ctx)
  end

  defp compile_ast({:union, branches}, opts, scope, ctx) do
    if Enum.any?(branches, &has_lookaround?/1) do
      compile_union_dfas(branches, opts, scope, ctx)
    else
      compile_plain_nfa_to_dfa(
        {:union, branches},
        opts,
        scope.b_in,
        scope.b_out,
        scope.track,
        ctx
      )
    end
  end

  defp compile_ast({:concat, parts}, opts, scope, ctx) do
    if Enum.any?(parts, &has_lookaround?/1) do
      compile_concat_with_lookarounds(parts, opts, scope, ctx)
    else
      compile_plain_nfa_to_dfa({:concat, parts}, opts, scope.b_in, scope.b_out, scope.track, ctx)
    end
  end

  defp compile_ast({:lookahead, :positive, sub}, opts, scope, ctx) do
    compile_split_lookaround({:lookahead, :positive, sub}, [], [], opts, scope, ctx)
  end

  defp compile_ast({:lookbehind, :positive, sub}, opts, scope, ctx) do
    compile_split_lookaround({:lookbehind, :positive, sub}, [], [], opts, scope, ctx)
  end

  defp compile_ast({:quantifier, q, _mode, sub} = ast, opts, scope, ctx) do
    if has_lookaround?(sub) do
      compile_quantified_lookaround(sub, q, opts, scope, ctx)
    else
      compile_plain_nfa_to_dfa(ast, opts, scope.b_in, scope.b_out, scope.track, ctx)
    end
  end

  defp compile_ast(ast, opts, scope, ctx) do
    compile_plain_nfa_to_dfa(ast, opts, scope.b_in, scope.b_out, scope.track, ctx)
  end

  defp compile_union_dfas(branches, opts, scope, ctx) do
    results =
      Enum.reduce_while(branches, {:ok, []}, fn branch, {:ok, acc} ->
        case compile_ast(branch, opts, scope, ctx) do
          {:ok, dfa} -> {:cont, {:ok, [dfa | acc]}}
          {:error, :unsatisfiable} -> {:cont, {:ok, acc}}
          {:error, :too_complex} -> {:halt, {:error, :too_complex}}
        end
      end)

    case results do
      {:error, reason} -> {:error, reason}
      {:ok, []} -> {:error, :unsatisfiable}
      {:ok, [single]} -> {:ok, single}
      {:ok, many} -> union_dfas(Enum.reverse(many), scope.b_in, scope.b_out, scope.track, ctx)
    end
  end

  defp compile_concat_with_lookarounds(parts, opts, scope, ctx) do
    case Enum.find_index(parts, &lookaround_node?/1) do
      nil ->
        # Lookaround is nested inside a quantifier (or unexpanded union)
        compile_nested_lookaround_concat(parts, opts, scope, ctx)

      i ->
        {left, [la_node | right]} = Enum.split(parts, i)
        compile_split_lookaround(la_node, left, right, opts, scope, ctx)
    end
  end

  defp compile_nested_lookaround_concat(parts, opts, scope, ctx) do
    idx = Enum.find_index(parts, &has_lookaround?/1)
    {left, [mid | right]} = Enum.split(parts, idx)

    compile_sequence_with_contexts(left, [mid | right], opts, scope, ctx, fn split_in, r_anc_s ->
      mid_scope = %{scope | anc_s: r_anc_s, b_in: split_in}

      if right == [] do
        compile_ast(mid, opts, mid_scope, ctx)
      else
        compile_sequence_with_contexts([mid], right, opts, mid_scope, ctx, fn split_in2,
                                                                              r_anc_s2 ->
          compile_parts_list(right, opts, %{scope | anc_s: r_anc_s2, b_in: split_in2}, ctx)
        end)
      end
    end)
  end

  # Exact boundary-context compilation of L · (?=A1)(?=A2)... · R
  defp compile_split_lookaround({:lookahead, :positive, sub}, left, right, opts, scope, ctx) do
    {more_las, rest_right} = Enum.split_while(right, &match?({:lookahead, :positive, _}, &1))
    all_subs = [sub | Enum.map(more_las, fn {:lookahead, :positive, s} -> s end)]

    rhs_ast =
      if(scope.anc_e,
        do: rebuild_concat_ast(rest_right),
        else: concat_with_sigma_star(rest_right)
      )

    sub_ext_asts = Enum.map(all_subs, &concat_with_sigma_star([&1]))

    # rhs_ast and all lookahead sub-expressions start at the exact lookahead split point,
    # so anc_s MUST be true (preventing any inner lookbehind from prepending sigma* before (?=...)).
    rhs_compiler = fn split_in, _r_anc_s ->
      rhs_scope = %{scope | anc_s: true, b_in: split_in}
      compile_and_intersect_all(rhs_ast, sub_ext_asts, opts, rhs_scope, ctx)
    end

    if left == [] do
      rhs_compiler.(scope.b_in, scope.anc_s)
    else
      r_start_flags =
        Enum.reduce(
          all_subs,
          detect_ast_start_flags(rhs_ast, opts),
          &merge_flags(detect_ast_start_flags(&1, opts), &2)
        )

      compile_sequence_with_contexts(
        left,
        rest_right,
        opts,
        scope,
        ctx,
        rhs_compiler,
        r_start_flags
      )
    end
  end

  # Exact boundary-context compilation of L · (?<=B1)(?<=B2)... · R
  defp compile_split_lookaround({:lookbehind, :positive, sub}, left, right, opts, scope, ctx) do
    {more_lbs, rest_right} = Enum.split_while(right, &match?({:lookbehind, :positive, _}, &1))
    all_subs = [sub | Enum.map(more_lbs, fn {:lookbehind, :positive, s} -> s end)]
    lhs_ast = if(scope.anc_s, do: rebuild_concat_ast(left), else: sigma_star_concat(left, opts))
    sub_ext_asts = Enum.map(all_subs, &sigma_star_concat([&1], opts))

    l_end_flags =
      Enum.reduce(
        all_subs,
        detect_ast_end_flags(lhs_ast, opts),
        &merge_flags(detect_ast_end_flags(&1, opts), &2)
      )

    r_start_flags = detect_ast_start_flags(rebuild_concat_ast(rest_right), opts)
    need_track = merge_flags(scope.track, r_start_flags)

    # lhs_ast and all lookbehind sub-expressions end at the exact lookbehind split point,
    # so anc_e MUST be true (preventing any inner lookahead from appending sigma* after (?<=...)).
    compile_lhs_all = fn end_ctx ->
      lhs_scope = %{scope | anc_e: true, b_out: end_ctx, track: need_track}
      compile_and_intersect_all(lhs_ast, sub_ext_asts, opts, lhs_scope, ctx)
    end

    if rest_right == [] do
      compile_lhs_all.(scope.b_out)
    else
      out_contexts = enumerate_out_contexts(l_end_flags, scope.b_out)

      reduce_context_union(out_contexts, scope, ctx, fn e ->
        with {:ok, constrained_l} <- compile_lhs_all.(e) do
          combine_left_and_right(
            constrained_l,
            {r_start_flags, l_end_flags, e},
            scope,
            ctx,
            fn split_in ->
              compile_parts_list(rest_right, opts, %{scope | anc_s: true, b_in: split_in}, ctx)
            end
          )
        end
      end)
    end
  end

  defp compile_and_intersect_all(base_ast, constraint_asts, opts, scope, ctx) do
    with {:ok, base_dfa} <- compile_ast(base_ast, opts, scope, ctx) do
      Enum.reduce_while(constraint_asts, {:ok, base_dfa}, fn sub_ast, {:ok, acc_dfa} ->
        with {:ok, sub_dfa} <- compile_ast(sub_ast, opts, scope, ctx),
             {:ok, inter} <- intersect_dfa(acc_dfa, sub_dfa) do
          {:cont, {:ok, inter}}
        else
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end
  end

  defp compile_sequence_with_contexts(
         left,
         right,
         opts,
         scope,
         ctx,
         rhs_compiler,
         override_r_start_flags \\ nil
       ) do
    if left == [] do
      rhs_compiler.(scope.b_in, scope.anc_s)
    else
      lhs_ast = rebuild_concat_ast(left)
      l_end_flags = detect_ast_end_flags(lhs_ast, opts)

      r_start_flags =
        override_r_start_flags || detect_ast_start_flags(rebuild_concat_ast(right), opts)

      need_track = merge_flags(scope.track, r_start_flags)
      out_contexts = enumerate_out_contexts(l_end_flags, scope.b_out)

      reduce_context_union(out_contexts, scope, ctx, fn e ->
        lhs_scope = %{scope | anc_e: true, b_out: e, track: need_track}

        with {:ok, dfa_l} <- compile_ast(lhs_ast, opts, lhs_scope, ctx) do
          combine_left_and_right(
            dfa_l,
            {r_start_flags, l_end_flags, e},
            scope,
            ctx,
            fn split_in ->
              rhs_compiler.(split_in, true)
            end
          )
        end
      end)
    end
  end

  defp combine_left_and_right(dfa_l, {r_start_flags, l_end_flags, e}, scope, ctx, rhs_fun) do
    split_contexts = reachable_exit_contexts(dfa_l, r_start_flags)

    reduce_context_union(split_contexts, scope, ctx, fn split_in ->
      with {:ok, dfa_l_sub} <- restrict_accepts_by_meta(dfa_l, split_in, r_start_flags),
           {:ok, dfa_r} <- rhs_fun.(split_in),
           {:ok, dfa_r_sub} <-
             restrict_start_by_out_ctx(dfa_r, e, l_end_flags, scope.b_out, ctx) do
        concat_dfas(dfa_l_sub, dfa_r_sub, scope.b_in, scope.b_out, scope.track, ctx)
      end
    end)
  end

  defp reduce_context_union(contexts, scope, ctx, fun) do
    results =
      Enum.reduce_while(contexts, {:ok, []}, fn item, {:ok, acc} ->
        case fun.(item) do
          {:ok, dfa} -> {:cont, {:ok, [dfa | acc]}}
          {:error, :unsatisfiable} -> {:cont, {:ok, acc}}
          {:error, :too_complex} -> {:halt, {:error, :too_complex}}
        end
      end)

    case results do
      {:error, reason} -> {:error, reason}
      {:ok, []} -> {:error, :unsatisfiable}
      {:ok, [single]} -> {:ok, single}
      {:ok, many} -> union_dfas(Enum.reverse(many), scope.b_in, scope.b_out, scope.track, ctx)
    end
  end

  defp compile_quantified_lookaround(sub, q, opts, scope, ctx) do
    sub_flags =
      merge_flags(detect_ast_start_flags(sub, opts), detect_ast_end_flags(sub, opts))

    if any_flag?(sub_flags) do
      compile_quantified_with_contexts(sub, q, opts, scope, ctx)
    else
      inner_scope = %{scope | anc_s: true, anc_e: true}

      with {:ok, sub_dfa} <- compile_ast(sub, opts, inner_scope, ctx) do
        quantify_dfa(sub_dfa, q, scope.b_in, scope.b_out, scope.track, ctx)
      end
    end
  end

  defp compile_quantified_with_contexts(sub, :question, opts, scope, ctx) do
    compile_union_dfas([:empty, sub], opts, %{scope | anc_s: true, anc_e: true}, ctx)
  end

  defp compile_quantified_with_contexts(sub, {m, n}, opts, scope, ctx)
       when is_integer(n) and n <= 16 do
    branches = for k <- m..n, do: sub |> List.duplicate(k) |> rebuild_concat_ast()
    compile_union_dfas(branches, opts, %{scope | anc_s: true, anc_e: true}, ctx)
  end

  defp compile_quantified_with_contexts(sub, q, opts, scope, ctx) when q in [:star, :plus] do
    start_flags = detect_ast_start_flags(sub, opts)
    end_flags = detect_ast_end_flags(sub, opts)
    need_track = merge_flags(scope.track, start_flags)
    in_contexts = enumerate_in_contexts(start_flags, scope.b_in, ctx)
    loop_out_contexts = enumerate_out_contexts(end_flags, scope.b_out)

    # Precompile sub for every reachable (c_in, c_out) with anc_s=true, anc_e=true
    # so iterations never absorb extra sigma* padding across iteration boundaries.
    compiled_exit =
      for c_in <- in_contexts, into: %{} do
        s = %{scope | anc_s: true, anc_e: true, b_in: c_in, track: need_track}
        {c_in, compile_ast(sub, opts, s, ctx)}
      end

    compiled_loop =
      for c_in <- in_contexts, c_out <- loop_out_contexts, into: %{} do
        s = %{scope | anc_s: true, anc_e: true, b_in: c_in, b_out: c_out, track: need_track}
        {{c_in, c_out}, compile_ast(sub, opts, s, ctx)}
      end

    has_too_complex? =
      Enum.any?(Map.values(compiled_exit), &(&1 == {:error, :too_complex})) or
        Enum.any?(Map.values(compiled_loop), &(&1 == {:error, :too_complex}))

    if has_too_complex? do
      {:error, :too_complex}
    else
      loop_spec = %{
        q: q,
        start_flags: start_flags,
        end_flags: end_flags,
        in_contexts: in_contexts,
        loop_out_contexts: loop_out_contexts,
        compiled_exit: compiled_exit,
        compiled_loop: compiled_loop
      }

      build_context_loop_dfa(loop_spec, scope, ctx)
    end
  end

  defp compile_quantified_with_contexts(_sub, _q, _opts, _scope, _ctx), do: {:error, :too_complex}

  defp build_context_loop_dfa(spec, scope, ctx) do
    init_in = canonical_in(scope.b_in, spec.start_flags, ctx)
    st = %{edges: %{}, next_id: 0, node_ids: %{}}
    {start_id, st} = get_ctx_node(st, {:state, init_in, nil})
    {accept_id, st} = alloc_ctx_node(st)
    st = if(spec.q == :star, do: add_edge(st, start_id, {:eps, accept_id}), else: st)

    hubs =
      [{init_in, nil}] ++
        for(c_in <- spec.in_contexts, c_out <- spec.loop_out_contexts, do: {c_in, c_out})

    st =
      Enum.reduce(hubs, st, fn {c_in, req_out}, acc_st ->
        {hub_id, acc_st} = get_ctx_node(acc_st, {:state, c_in, req_out})

        acc_st
        |> wire_loop_exit(hub_id, accept_id, c_in, req_out, spec, scope, ctx)
        |> wire_loop_steps(hub_id, c_in, req_out, spec, ctx)
      end)

    nfa = %{start: start_id, accept: accept_id, edges: st.edges, next_id: st.next_id}

    with {:ok, dfa} <- nfa_to_dfa(nfa, ctx, scope.b_in, scope.b_out, scope.track),
         do: prune_dfa(dfa)
  end

  defp wire_loop_exit(st, hub_id, accept_id, c_in, req_out, spec, scope, ctx) do
    with {:ok, dfa} <- Map.get(spec.compiled_exit, c_in, {:error, :unsatisfiable}),
         {:ok, dfa_r} <- maybe_restrict_start(dfa, req_out, spec.end_flags, scope.b_out, ctx) do
      splice_dfa_between(st, hub_id, dfa_r, accept_id)
    else
      _ -> st
    end
  end

  defp wire_loop_steps(st, hub_id, c_in, req_out, spec, ctx) do
    Enum.reduce(spec.loop_out_contexts, st, fn next_out, acc_st ->
      with {:ok, dfa} <- Map.get(spec.compiled_loop, {c_in, next_out}, {:error, :unsatisfiable}),
           {:ok, dfa_r} <- maybe_restrict_start(dfa, req_out, spec.end_flags, next_out, ctx) do
        wire_loop_targets(acc_st, hub_id, dfa_r, next_out, spec.start_flags)
      else
        _ -> acc_st
      end
    end)
  end

  defp wire_loop_targets(st, hub_id, dfa_r, next_out, start_flags) do
    Enum.reduce(reachable_exit_contexts(dfa_r, start_flags), st, fn next_in, acc ->
      case restrict_accepts_by_meta(dfa_r, next_in, start_flags) do
        {:ok, dfa_piece} ->
          {target_id, acc2} = get_ctx_node(acc, {:state, next_in, next_out})
          splice_dfa_between(acc2, hub_id, dfa_piece, target_id)

        {:error, :unsatisfiable} ->
          acc
      end
    end)
  end

  defp maybe_restrict_start(dfa, nil, _flags, _b_out, _ctx), do: {:ok, dfa}

  defp maybe_restrict_start(dfa, req_out, flags, b_out, ctx) do
    restrict_start_by_out_ctx(dfa, req_out, flags, b_out, ctx)
  end

  defp get_ctx_node(st, key) do
    case Map.fetch(st.node_ids, key) do
      {:ok, id} ->
        {id, st}

      :error ->
        id = st.next_id
        {id, %{st | next_id: id + 1, node_ids: Map.put(st.node_ids, key, id)}}
    end
  end

  defp alloc_ctx_node(st), do: {st.next_id, %{st | next_id: st.next_id + 1}}

  defp splice_dfa_between(st, from_id, dfa, to_id) do
    {nfa_p, next_id} = dfa_to_nfa(dfa, st.next_id)
    merged_edges = Map.merge(st.edges, nfa_p.edges)
    st1 = %{st | edges: merged_edges, next_id: next_id}
    st2 = add_edge(st1, from_id, {:eps, nfa_p.start})

    Enum.reduce(nfa_p.accepts, st2, fn a, acc ->
      add_edge(acc, a, {:eps, to_id})
    end)
  end

  defp compile_parts_list([], _opts, scope, ctx),
    do: {:ok, empty_string_dfa(scope.b_in, scope.track, ctx)}

  defp compile_parts_list([single], opts, scope, ctx),
    do: compile_ast(single, opts, scope, ctx)

  defp compile_parts_list(parts, opts, scope, ctx),
    do: compile_ast({:concat, parts}, opts, scope, ctx)

  defp concat_with_sigma_star(parts) do
    sigma_star = {:quantifier, :star, :greedy, :sigma}

    case List.last(parts) do
      ^sigma_star -> rebuild_concat_ast(parts)
      _ -> rebuild_concat_ast(parts ++ [sigma_star])
    end
  end

  defp sigma_star_concat(parts, opts) do
    sigma_star = {:quantifier, :star, :greedy, :sigma}

    guard =
      if(Keyword.get(opts, :newline, :lf) in [:crlf, :anycrlf, :any],
        do: [:match_start],
        else: []
      )

    case parts do
      [^sigma_star | _] -> rebuild_concat_ast(parts)
      _ -> rebuild_concat_ast([sigma_star | guard ++ parts])
    end
  end

  # NFA construction (for lookaround-free AST subtrees)

  defp compile_plain_nfa_to_dfa(ast, opts, b_in, b_out, track, ctx) do
    with {:ok, nfa} <- build_nfa(ast, opts),
         {:ok, dfa} <- nfa_to_dfa(nfa, ctx, b_in, b_out, track) do
      prune_dfa(dfa)
    end
  end

  defp build_nfa(ast, opts) do
    init = %{edges: %{}, next_id: 0}

    case thompson(ast, opts, init) do
      {:ok, start, accept, st} ->
        {:ok, %{start: start, accept: accept, edges: st.edges, next_id: st.next_id}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp alloc(st), do: {st.next_id, %{st | next_id: st.next_id + 1}}

  defp add_edge(st, from, edge) do
    %{st | edges: Map.update(st.edges, from, [edge], &[edge | &1])}
  end

  defp thompson(:sigma, opts, st) do
    {s, st} = alloc(st)
    {a, st} = alloc(st)
    {:ok, s, a, add_edge(st, s, {:chars, CharClass.universe(opts), a})}
  end

  defp thompson(:empty, _opts, st) do
    {s, st} = alloc(st)
    {a, st} = alloc(st)
    {:ok, s, a, add_edge(st, s, {:eps, a})}
  end

  defp thompson({:literal, []}, _opts, st), do: thompson(:empty, [], st)

  defp thompson({:literal, cps}, opts, st) do
    {start, st} = alloc(st)

    {last, st} =
      Enum.reduce(cps, {start, st}, fn cp, {cur, acc_st} ->
        {next, acc_st} = alloc(acc_st)
        set = CharClass.resolve({:literal, cp}, opts)
        {next, add_edge(acc_st, cur, {:chars, set, next})}
      end)

    {:ok, start, last, st}
  end

  defp thompson(:generic_newline, opts, st) do
    branches =
      opts
      |> CharClass.generic_newlines()
      |> Enum.map(&{:literal, String.to_charlist(&1)})

    thompson({:union, branches}, opts, st)
  end

  defp thompson(:word_boundary, _opts, st), do: guard_nfa(:wb, st)
  defp thompson(:non_word_boundary, _opts, st), do: guard_nfa(:nwb, st)
  defp thompson(:match_start, _opts, st), do: guard_nfa(:ms, st)
  defp thompson(:string_start, _opts, st), do: guard_nfa(:bos, st)
  defp thompson(:string_end, _opts, st), do: guard_nfa(:eos, st)

  defp thompson(:line_start, opts, st) do
    guard = if(:multiline in opts[:regex_opts], do: :bol, else: :bos)
    guard_nfa(guard, st)
  end

  defp thompson(:line_end, opts, st) do
    guard = if(:multiline in opts[:regex_opts], do: :eol, else: :eos)
    guard_nfa(guard, st)
  end

  defp thompson({:capture, _idx, sub}, opts, st), do: thompson(sub, opts, st)

  defp thompson({:scoped_flags, on, off, sub}, opts, st) do
    thompson(sub, CharClass.apply_flags(opts, on, off), st)
  end

  defp thompson({:concat, parts}, opts, st), do: thompson_concat(parts, opts, st)

  defp thompson({:union, branches}, opts, st) do
    {s, st} = alloc(st)
    {a, st} = alloc(st)

    Enum.reduce_while(branches, {:ok, st}, fn branch, {:ok, acc_st} ->
      case thompson(branch, opts, acc_st) do
        {:ok, bs, ba, next_st} ->
          next_st = next_st |> add_edge(s, {:eps, bs}) |> add_edge(ba, {:eps, a})
          {:cont, {:ok, next_st}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, final_st} -> {:ok, s, a, final_st}
      {:error, reason} -> {:error, reason}
    end
  end

  defp thompson({:quantifier, :star, _mode, sub}, opts, st) do
    with {:ok, bs, ba, st} <- thompson(sub, opts, st) do
      {s, st} = alloc(st)
      {a, st} = alloc(st)

      st =
        st
        |> add_edge(s, {:eps, bs})
        |> add_edge(s, {:eps, a})
        |> add_edge(ba, {:eps, bs})
        |> add_edge(ba, {:eps, a})

      {:ok, s, a, st}
    end
  end

  defp thompson({:quantifier, :plus, _mode, sub}, opts, st) do
    with {:ok, bs, ba, st} <- thompson(sub, opts, st) do
      {s, st} = alloc(st)
      {a, st} = alloc(st)

      st =
        st
        |> add_edge(s, {:eps, bs})
        |> add_edge(ba, {:eps, bs})
        |> add_edge(ba, {:eps, a})

      {:ok, s, a, st}
    end
  end

  defp thompson({:quantifier, :question, _mode, sub}, opts, st) do
    with {:ok, bs, ba, st} <- thompson(sub, opts, st) do
      {s, st} = alloc(st)
      {a, st} = alloc(st)
      st = st |> add_edge(s, {:eps, bs}) |> add_edge(s, {:eps, a}) |> add_edge(ba, {:eps, a})
      {:ok, s, a, st}
    end
  end

  defp thompson({:quantifier, {m, nil}, _mode, sub}, opts, st) do
    if m > @max_repeat_unroll do
      {:error, :too_complex}
    else
      parts = List.duplicate(sub, m) ++ [{:quantifier, :star, :greedy, sub}]
      thompson_concat(parts, opts, st)
    end
  end

  defp thompson({:quantifier, {m, n}, _mode, sub}, opts, st) do
    if n > @max_repeat_unroll do
      {:error, :too_complex}
    else
      req = List.duplicate(sub, m)
      opt = List.duplicate({:quantifier, :question, :greedy, sub}, n - m)
      thompson_concat(req ++ opt, opts, st)
    end
  end

  defp thompson(char_node, opts, st) do
    {s, st} = alloc(st)
    {a, st} = alloc(st)
    set = CharClass.resolve(char_node, opts)

    if IntervalSet.empty?(set) do
      {:ok, s, a, st}
    else
      {:ok, s, a, add_edge(st, s, {:chars, set, a})}
    end
  end

  defp guard_nfa(kind, st) do
    {s, st} = alloc(st)
    {a, st} = alloc(st)
    {:ok, s, a, add_edge(st, s, {kind, a})}
  end

  defp thompson_concat([], _opts, st), do: thompson(:empty, [], st)
  defp thompson_concat([single], opts, st), do: thompson(single, opts, st)

  defp thompson_concat([first | rest], opts, st) do
    with {:ok, start, cur_a, st} <- thompson(first, opts, st) do
      Enum.reduce_while(rest, {:ok, cur_a, st}, fn part, {:ok, prev_a, acc_st} ->
        case thompson(part, opts, acc_st) do
          {:ok, ps, pa, next_st} ->
            {:cont, {:ok, pa, add_edge(next_st, prev_a, {:eps, ps})}}

          {:error, reason} ->
            {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, final_a, final_st} -> {:ok, start, final_a, final_st}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # Subset construction: NFA -> Symbolic DFA with exact boundary contexts and indexed minterms

  defp nfa_to_dfa(nfa, ctx, b_in, b_out, extra_track) do
    nfa_flags = detect_nfa_guards(nfa.edges)
    flags = merge_flags(nfa_flags, extra_track)
    {init_at_s, init_prev_w, init_prev_nl, init_prev_cr} = b_in

    start_key =
      make_macro_key(
        nfa,
        MapSet.new([nfa.start]),
        init_at_s,
        init_prev_w,
        init_prev_nl,
        init_prev_cr,
        flags,
        ctx
      )

    env = %{
      nfa: nfa,
      ctx: ctx,
      nfa_flags: nfa_flags,
      flags: flags,
      b_out: b_out,
      char_index: index_nfa_char_edges(nfa.edges, ctx)
    }

    state_map = %{start_key => 0}
    state_meta = %{0 => key_meta(start_key)}
    queue = :queue.from_list([{start_key, 0}])
    bfs_determinize(queue, state_map, state_meta, %{}, MapSet.new(), 1, env)
  end

  defp index_nfa_char_edges(edges, ctx) do
    {indexed, _cache} =
      Enum.reduce(edges, {%{}, %{}}, fn {state, edge_list}, {idx_acc, cache} ->
        {char_entries, cache2} =
          Enum.reduce(edge_list, {[], cache}, fn
            {:chars, set, target}, {list, c} ->
              {m_indices, c2} = resolve_set_minterms(set, ctx, c)
              {[{m_indices, target} | list], c2}

            _, acc ->
              acc
          end)

        if char_entries == [] do
          {idx_acc, cache2}
        else
          {Map.put(idx_acc, state, char_entries), cache2}
        end
      end)

    indexed
  end

  defp resolve_set_minterms(set, ctx, cache) do
    case Map.fetch(cache, set) do
      {:ok, indices} ->
        {indices, cache}

      :error ->
        indices =
          for i <- 0..(ctx.m_count - 1), IntervalSet.member?(set, elem(ctx.rep_cps, i)), do: i

        {indices, Map.put(cache, set, indices)}
    end
  end

  defp detect_nfa_guards(edges) do
    Enum.reduce(edges, @empty_flags, fn {_s, list}, acc ->
      Enum.reduce(list, acc, fn
        {:wb, _}, a -> %{a | wb?: true}
        {:nwb, _}, a -> %{a | wb?: true}
        {:bol, _}, a -> %{a | bol?: true}
        {:eol, _}, a -> %{a | eol?: true}
        {:bos, _}, a -> %{a | bos?: true}
        {:eos, _}, a -> %{a | eos?: true}
        {:ms, _}, a -> %{a | ms?: true}
        _, a -> a
      end)
    end)
  end

  defp make_macro_key(nfa, states, at_start?, prev_word?, prev_nl?, prev_cr?, flags, ctx) do
    closed = backward_closure(nfa.edges, states, at_start?)
    track_cr? = track_cr?(ctx, flags)

    {
      closed,
      if(flags.bos?, do: at_start?, else: nil),
      if(flags.wb?, do: prev_word?, else: nil),
      if(flags.bol?, do: prev_nl?, else: nil),
      if(track_cr?, do: prev_cr?, else: nil)
    }
  end

  defp track_cr?(ctx, flags) do
    (ctx.newline == :crlf and (flags.bol? or flags.ms?)) or
      (ctx.newline in [:anycrlf, :any] and (flags.bol? or flags.eol? or flags.ms?))
  end

  defp key_meta({_closed, at_s, prev_w, prev_nl, prev_cr}),
    do: {at_s, prev_w, prev_nl, prev_cr}

  # Only cross :bol at at_start?; post-newline :bol requires a following char (forward_char_closure)
  # or non-EOS end_closure (in PCRE2 /m, ^ never matches at EOF after a trailing newline).
  defp backward_closure(edges, states, at_start?) do
    closure_loop(MapSet.to_list(states), states, edges, fn
      {:eps, to} -> to
      {:bos, to} when at_start? -> to
      {:bol, to} when at_start? -> to
      _ -> nil
    end)
  end

  defp forward_char_closure(
         edges,
         states,
         {at_start?, prev_word?, prev_nl?, prev_cr?},
         {next_word?, next_nl?, next_lf?}
       ) do
    split_crlf? = prev_cr? and next_lf?

    closure_loop(MapSet.to_list(states), states, edges, fn
      {:eps, to} -> to
      {:bos, to} when at_start? -> to
      {:bol, to} when prev_nl? and not split_crlf? -> to
      {:eol, to} when next_nl? and not split_crlf? -> to
      {:ms, to} when not split_crlf? -> to
      {:wb, to} when prev_word? != next_word? -> to
      {:nwb, to} when prev_word? == next_word? -> to
      _ -> nil
    end)
  end

  defp end_closure(
         edges,
         states,
         at_start?,
         prev_word?,
         prev_nl?,
         prev_cr?,
         {end_eos?, end_next_w?, end_next_nl?, end_next_lf?}
       ) do
    split_crlf? = prev_cr? and end_next_lf?

    closure_loop(MapSet.to_list(states), states, edges, fn
      {:eps, to} -> to
      {:bos, to} when at_start? -> to
      {:bol, to} when at_start? or (prev_nl? and not end_eos? and not split_crlf?) -> to
      {:eos, to} when end_eos? -> to
      {:eol, to} when end_eos? or (end_next_nl? and not split_crlf?) -> to
      {:ms, to} when not split_crlf? -> to
      {:wb, to} when prev_word? != end_next_w? -> to
      {:nwb, to} when prev_word? == end_next_w? -> to
      _ -> nil
    end)
  end

  defp closure_loop([], visited, _edges, _pred), do: visited

  defp closure_loop([cur | rest], visited, edges, pred) do
    {next_stack, next_visited} =
      edges
      |> Map.get(cur, [])
      |> Enum.reduce({rest, visited}, fn edge, {stack, vis} ->
        case pred.(edge) do
          nil ->
            {stack, vis}

          target ->
            if MapSet.member?(vis, target) do
              {stack, vis}
            else
              {[target | stack], MapSet.put(vis, target)}
            end
        end
      end)

    closure_loop(next_stack, next_visited, edges, pred)
  end

  defp bfs_determinize(queue, state_map, state_meta, transitions, accepts, next_id, env) do
    case :queue.out(queue) do
      {:empty, _} ->
        {:ok,
         %{
           start: 0,
           accepts: accepts,
           transitions: transitions,
           minterms: env.ctx.minterms,
           min_dist: %{},
           state_meta: state_meta
         }}

      {{:value, {key, id}}, rest_q} ->
        accepts = maybe_mark_accept(accepts, id, key, env)

        step_result =
          expand_dfa_state(key, id, rest_q, state_map, state_meta, transitions, next_id, env)

        case step_result do
          {:ok, q2, map2, meta2, trans2, id2} ->
            bfs_determinize(q2, map2, meta2, trans2, accepts, id2, env)

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp maybe_mark_accept(accepts, id, {states, at_s, prev_w, prev_nl, prev_cr}, env) do
    end_states =
      end_closure(
        env.nfa.edges,
        states,
        at_s == true,
        prev_w == true,
        prev_nl == true,
        prev_cr == true,
        env.b_out
      )

    if MapSet.member?(end_states, env.nfa.accept), do: MapSet.put(accepts, id), else: accepts
  end

  defp expand_dfa_state(
         {states, at_s, prev_w, prev_nl, prev_cr},
         id,
         queue,
         state_map,
         state_meta,
         transitions,
         next_id,
         env
       ) do
    %{nfa: nfa, ctx: ctx, nfa_flags: nfa_flags, flags: flags, char_index: char_index} = env
    needs_forward? = nfa_flags.wb? or nfa_flags.eol? or nfa_flags.bol? or nfa_flags.ms?

    moved_by_m =
      if needs_forward? do
        prev_ctx = {at_s == true, prev_w == true, prev_nl == true, prev_cr == true}
        move_with_forward_buckets(nfa.edges, char_index, states, prev_ctx, ctx.forward_buckets)
      else
        move_indexed(char_index, states)
      end

    moved_by_m
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce_while({:ok, queue, state_map, state_meta, [], next_id}, fn {m_idx, moved},
                                                                              {:ok, q, sm, meta,
                                                                               edges, nid} ->
      next_w = elem(ctx.m_word, m_idx)
      {next_nl, next_cr} = next_newline_state(ctx, m_idx, prev_cr)
      next_key = make_macro_key(nfa, moved, false, next_w, next_nl, next_cr, flags, ctx)
      register_dfa_transition(next_key, m_idx, q, sm, meta, edges, nid)
    end)
    |> case do
      {:ok, q2, sm2, meta2, edges, nid2} ->
        {:ok, q2, sm2, meta2, Map.put(transitions, id, Enum.reverse(edges)), nid2}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp move_indexed(char_index, states) do
    Enum.reduce(states, %{}, fn s, acc ->
      case Map.fetch(char_index, s) do
        :error ->
          acc

        {:ok, entries} ->
          Enum.reduce(entries, acc, fn {m_indices, target}, inner ->
            Enum.reduce(m_indices, inner, fn m_idx, m_acc ->
              Map.update(m_acc, m_idx, MapSet.new([target]), &MapSet.put(&1, target))
            end)
          end)
      end
    end)
  end

  defp move_with_forward_buckets(edges, char_index, states, prev_ctx, buckets) do
    Enum.reduce(buckets, %{}, fn {next_ctx, m_list}, acc ->
      pre = forward_char_closure(edges, states, prev_ctx, next_ctx)
      m_set = MapSet.new(m_list)
      accumulate_filtered_moves(pre, char_index, m_set, acc)
    end)
  end

  defp accumulate_filtered_moves(states, char_index, m_set, acc) do
    Enum.reduce(states, acc, fn s, s_acc ->
      case Map.fetch(char_index, s) do
        :error -> s_acc
        {:ok, entries} -> add_filtered_entries(entries, m_set, s_acc)
      end
    end)
  end

  defp add_filtered_entries(entries, m_set, acc) do
    Enum.reduce(entries, acc, fn {m_indices, target}, inner ->
      Enum.reduce(m_indices, inner, fn m_idx, m_acc ->
        if MapSet.member?(m_set, m_idx) do
          Map.update(m_acc, m_idx, MapSet.new([target]), &MapSet.put(&1, target))
        else
          m_acc
        end
      end)
    end)
  end

  defp next_newline_state(%{newline: :crlf} = ctx, m_idx, prev_cr) do
    is_cr? = elem(ctx.m_cr, m_idx)
    is_lf? = elem(ctx.m_lf, m_idx)
    {prev_cr == true and is_lf?, is_cr?}
  end

  defp next_newline_state(%{newline: nl} = ctx, m_idx, _prev_cr) when nl in [:anycrlf, :any] do
    {elem(ctx.m_nl, m_idx), elem(ctx.m_cr, m_idx)}
  end

  defp next_newline_state(ctx, m_idx, _prev_cr) do
    {elem(ctx.m_nl, m_idx), false}
  end

  defp register_dfa_transition(next_key, m_idx, q, sm, meta, edges, nid) do
    case Map.fetch(sm, next_key) do
      {:ok, existing_id} ->
        {:cont, {:ok, q, sm, meta, [{m_idx, existing_id} | edges], nid}}

      :error when nid >= @max_dfa_states ->
        {:halt, {:error, :too_complex}}

      :error ->
        {:cont,
         {:ok, :queue.in({next_key, nid}, q), Map.put(sm, next_key, nid),
          Map.put(meta, nid, key_meta(next_key)), [{m_idx, nid} | edges], nid + 1}}
    end
  end

  # Boundary context enumeration, projection, and DFA restriction helpers

  defp has_out_flags?(flags), do: flags.eos? or flags.wb? or flags.eol? or flags.ms?
  defp has_in_flags?(flags), do: flags.bos? or flags.wb? or flags.bol? or flags.ms?

  defp enumerate_out_contexts(flags, default_out) do
    if has_out_flags?(flags) do
      [
        {true, false, true, false},
        {false, false, true, true},
        {false, false, true, false},
        {false, false, false, false},
        {false, true, false, false}
      ]
      |> Enum.uniq_by(&project_out(&1, flags))
    else
      [default_out]
    end
  end

  defp enumerate_in_contexts(flags, default_in, ctx) do
    if has_in_flags?(flags) do
      base = [
        {true, false, true, false},
        {false, false, true, false},
        {false, false, false, false},
        {false, true, false, false}
      ]

      all =
        if track_cr?(ctx, flags) do
          base ++ [{false, false, false, true}]
        else
          base
        end

      all
      |> Enum.map(&canonical_in(&1, flags, ctx))
      |> Enum.uniq()
    else
      [default_in]
    end
  end

  defp canonical_in({at_s, prev_w, prev_nl, prev_cr}, flags, ctx) do
    track_cr? = track_cr?(ctx, flags)

    {
      if(flags.bos?, do: at_s == true, else: false),
      if(flags.wb?, do: prev_w == true, else: false),
      if(flags.bol?, do: prev_nl == true, else: false),
      if(track_cr?, do: prev_cr == true, else: false)
    }
  end

  defp project_out({at_eos, next_w, next_nl, next_lf}, flags) do
    {
      if(flags.eos?, do: at_eos, else: nil),
      if(flags.wb?, do: next_w, else: nil),
      if(flags.eol?, do: at_eos or next_nl, else: nil),
      if(flags.ms? or flags.eol?, do: next_lf, else: nil)
    }
  end

  defp project_in({at_s, prev_w, prev_nl, prev_cr}, flags) do
    {
      if(flags.bos?, do: at_s == true, else: nil),
      if(flags.wb?, do: prev_w == true, else: nil),
      if(flags.bol?, do: prev_nl == true, else: nil),
      if(flags.bol? or flags.ms?, do: prev_cr == true, else: nil)
    }
  end

  defp reachable_exit_contexts(dfa, flags) do
    if has_in_flags?(flags) do
      dfa.accepts
      |> Enum.map(fn s ->
        {at_s, prev_w, prev_nl, prev_cr} = Map.get(dfa.state_meta, s, @bos_in)

        {
          if(flags.bos?, do: at_s == true, else: false),
          if(flags.wb?, do: prev_w == true, else: false),
          if(flags.bol?, do: prev_nl == true, else: false),
          if(flags.bol? or flags.ms?, do: prev_cr == true, else: false)
        }
      end)
      |> Enum.uniq()
    else
      [@bos_in]
    end
  end

  defp restrict_accepts_by_meta(dfa, target_in, flags) do
    if has_in_flags?(flags) do
      target_proj = project_in(target_in, flags)

      kept =
        MapSet.filter(dfa.accepts, fn s ->
          meta = Map.get(dfa.state_meta, s, @bos_in)
          project_in(meta, flags) == target_proj
        end)

      if MapSet.size(kept) == 0 do
        {:error, :unsatisfiable}
      else
        prune_dfa(%{dfa | accepts: kept})
      end
    else
      {:ok, dfa}
    end
  end

  defp restrict_start_by_out_ctx(dfa, target_out, flags, outer_b_out, ctx) do
    if has_out_flags?(flags) do
      target_proj = project_out(target_out, flags)
      orig_start = dfa.start

      # Allocate a fresh start state so loops back into orig_start are unaffected
      max_id =
        dfa.transitions
        |> Map.keys()
        |> Enum.concat(MapSet.to_list(dfa.accepts))
        |> Enum.concat([orig_start])
        |> Enum.max()

      new_start = max_id + 1

      kept_edges =
        dfa.transitions
        |> Map.get(orig_start, [])
        |> Enum.filter(fn {m_idx, _to} ->
          edge_out = {
            false,
            elem(ctx.m_word, m_idx),
            elem(ctx.m_nl, m_idx),
            ctx.newline in [:crlf, :anycrlf, :any] and elem(ctx.m_lf, m_idx)
          }

          project_out(edge_out, flags) == target_proj
        end)

      accepts_empty? =
        MapSet.member?(dfa.accepts, orig_start) and project_out(outer_b_out, flags) == target_proj

      new_accepts =
        if accepts_empty? do
          MapSet.put(dfa.accepts, new_start)
        else
          dfa.accepts
        end

      new_trans = Map.put(dfa.transitions, new_start, kept_edges)

      new_meta =
        Map.put(dfa.state_meta, new_start, Map.get(dfa.state_meta, orig_start, @bos_in))

      prune_dfa(%{
        dfa
        | start: new_start,
          accepts: new_accepts,
          transitions: new_trans,
          state_meta: new_meta
      })
    else
      {:ok, dfa}
    end
  end

  # DFA Algebra: intersection, union, concatenation, quantification, pruning

  defp empty_string_dfa(b_in, track, ctx) do
    {at_s, prev_w, prev_nl, prev_cr} = b_in
    track_cr? = ctx.newline == :crlf and track.bol?

    meta = {
      if(track.bos?, do: at_s, else: nil),
      if(track.wb?, do: prev_w, else: nil),
      if(track.bol?, do: prev_nl, else: nil),
      if(track_cr?, do: prev_cr, else: nil)
    }

    %{
      start: 0,
      accepts: MapSet.new([0]),
      transitions: %{0 => []},
      minterms: ctx.minterms,
      min_dist: %{0 => 0},
      state_meta: %{0 => meta}
    }
  end

  defp intersect_dfa(dfa1, dfa2) do
    env = %{
      dfa1: dfa1,
      dfa2: dfa2,
      t1: to_transition_maps(dfa1.transitions),
      t2: to_transition_maps(dfa2.transitions)
    }

    start_pair = {dfa1.start, dfa2.start}
    queue = :queue.from_list([{start_pair, 0}])
    state_map = %{start_pair => 0}
    state_meta = %{0 => merge_state_meta(dfa1, dfa1.start, dfa2, dfa2.start)}

    with {:ok, raw} <- bfs_product(queue, state_map, state_meta, %{}, MapSet.new(), 1, env) do
      prune_dfa(raw)
    end
  end

  defp merge_state_meta(dfa1, s1, dfa2, s2) do
    {a1, w1, n1, c1} = Map.get(dfa1.state_meta, s1, {nil, nil, nil, nil})
    {a2, w2, n2, c2} = Map.get(dfa2.state_meta, s2, {nil, nil, nil, nil})
    {merge_opt(a1, a2), merge_opt(w1, w2), merge_opt(n1, n2), merge_opt(c1, c2)}
  end

  defp merge_opt(nil, v), do: v
  defp merge_opt(v, _), do: v

  defp bfs_product(queue, state_map, state_meta, transitions, accepts, next_id, env) do
    case :queue.out(queue) do
      {:empty, _} ->
        {:ok,
         %{
           start: 0,
           accepts: accepts,
           transitions: transitions,
           minterms: env.dfa1.minterms,
           min_dist: %{},
           state_meta: state_meta
         }}

      {{:value, {{s1, s2}, id}}, rest_q} ->
        accepts =
          if MapSet.member?(env.dfa1.accepts, s1) and MapSet.member?(env.dfa2.accepts, s2) do
            MapSet.put(accepts, id)
          else
            accepts
          end

        m1 = Map.get(env.t1, s1, %{})
        m2 = Map.get(env.t2, s2, %{})

        case expand_product_edges(m1, m2, rest_q, state_map, state_meta, next_id, env) do
          {:ok, q2, sm2, meta2, edges, nid2} ->
            bfs_product(q2, sm2, meta2, Map.put(transitions, id, edges), accepts, nid2, env)

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp expand_product_edges(m1, m2, queue, state_map, state_meta, next_id, env) do
    Enum.reduce_while(m1, {:ok, queue, state_map, state_meta, [], next_id}, fn {m_idx, n1},
                                                                               {:ok, q, sm, meta,
                                                                                edges, nid} ->
      case Map.fetch(m2, m_idx) do
        {:ok, n2} ->
          pair = {n1, n2}

          case Map.fetch(sm, pair) do
            {:ok, existing_id} ->
              {:cont, {:ok, q, sm, meta, [{m_idx, existing_id} | edges], nid}}

            :error when nid >= @max_dfa_states ->
              {:halt, {:error, :too_complex}}

            :error ->
              merged_m = merge_state_meta(env.dfa1, n1, env.dfa2, n2)

              {:cont,
               {:ok, :queue.in({pair, nid}, q), Map.put(sm, pair, nid),
                Map.put(meta, nid, merged_m), [{m_idx, nid} | edges], nid + 1}}
          end

        :error ->
          {:cont, {:ok, q, sm, meta, edges, nid}}
      end
    end)
  end

  defp concat_dfas(dfa1, dfa2, b_in, b_out, track, ctx) do
    {nfa1, next_id} = dfa_to_nfa(dfa1, 0)
    {nfa2, id2} = dfa_to_nfa(dfa2, next_id)

    edges = Map.merge(nfa1.edges, nfa2.edges)

    edges_linked =
      Enum.reduce(nfa1.accepts, edges, fn a, acc ->
        Map.update(acc, a, [{:eps, nfa2.start}], &[{:eps, nfa2.start} | &1])
      end)

    {accept, final_edges, final_id} = unify_accepts(nfa2.accepts, edges_linked, id2)
    nfa = %{start: nfa1.start, accept: accept, edges: final_edges, next_id: final_id}

    with {:ok, dfa} <- nfa_to_dfa(nfa, ctx, b_in, b_out, track) do
      prune_dfa(dfa)
    end
  end

  defp union_dfas(dfas, b_in, b_out, track, ctx) do
    {nfas, next_id} =
      Enum.map_reduce(dfas, 1, fn dfa, offset ->
        dfa_to_nfa(dfa, offset)
      end)

    start = 0
    accept = next_id

    edges =
      Enum.reduce(nfas, %{start => []}, fn nfa, acc ->
        acc
        |> Map.merge(nfa.edges)
        |> Map.update(start, [{:eps, nfa.start}], &[{:eps, nfa.start} | &1])
        |> then(fn e ->
          Enum.reduce(nfa.accepts, e, fn a, a_acc ->
            Map.update(a_acc, a, [{:eps, accept}], &[{:eps, accept} | &1])
          end)
        end)
      end)

    nfa = %{start: start, accept: accept, edges: edges, next_id: accept + 1}

    with {:ok, dfa} <- nfa_to_dfa(nfa, ctx, b_in, b_out, track) do
      prune_dfa(dfa)
    end
  end

  defp quantify_dfa(dfa, :star, b_in, b_out, track, ctx) do
    {nfa1, next_id} = dfa_to_nfa(dfa, 1)
    start = 0
    accept = next_id

    edges =
      nfa1.edges
      |> Map.put(start, [{:eps, nfa1.start}, {:eps, accept}])
      |> then(fn e ->
        Enum.reduce(nfa1.accepts, e, fn a, acc ->
          Map.update(
            acc,
            a,
            [{:eps, nfa1.start}, {:eps, accept}],
            &[{:eps, nfa1.start}, {:eps, accept} | &1]
          )
        end)
      end)

    nfa = %{start: start, accept: accept, edges: edges, next_id: accept + 1}
    with {:ok, res} <- nfa_to_dfa(nfa, ctx, b_in, b_out, track), do: prune_dfa(res)
  end

  defp quantify_dfa(dfa, :plus, b_in, b_out, track, ctx) do
    {nfa1, next_id} = dfa_to_nfa(dfa, 1)
    start = 0
    accept = next_id

    edges =
      nfa1.edges
      |> Map.put(start, [{:eps, nfa1.start}])
      |> then(fn e ->
        Enum.reduce(nfa1.accepts, e, fn a, acc ->
          Map.update(
            acc,
            a,
            [{:eps, nfa1.start}, {:eps, accept}],
            &[{:eps, nfa1.start}, {:eps, accept} | &1]
          )
        end)
      end)

    nfa = %{start: start, accept: accept, edges: edges, next_id: accept + 1}
    with {:ok, res} <- nfa_to_dfa(nfa, ctx, b_in, b_out, track), do: prune_dfa(res)
  end

  defp quantify_dfa(dfa, :question, b_in, b_out, track, ctx) do
    union_dfas([empty_string_dfa(b_in, track, ctx), dfa], b_in, b_out, track, ctx)
  end

  defp quantify_dfa(_dfa, {m, nil}, _b_in, _b_out, _track, _ctx) when m > @max_repeat_unroll,
    do: {:error, :too_complex}

  defp quantify_dfa(_dfa, {_m, n}, _b_in, _b_out, _track, _ctx)
       when is_integer(n) and n > @max_repeat_unroll,
       do: {:error, :too_complex}

  defp quantify_dfa(dfa, {m, nil}, b_in, b_out, track, ctx) do
    with {:ok, req} <- repeat_dfa(dfa, m, b_in, b_out, track, ctx),
         {:ok, star} <- quantify_dfa(dfa, :star, b_in, b_out, track, ctx) do
      concat_dfas(req, star, b_in, b_out, track, ctx)
    end
  end

  defp quantify_dfa(dfa, {m, n}, b_in, b_out, track, ctx) do
    with {:ok, req} <- repeat_dfa(dfa, m, b_in, b_out, track, ctx),
         {:ok, opt_one} <- quantify_dfa(dfa, :question, b_in, b_out, track, ctx),
         {:ok, opt_rest} <- repeat_dfa(opt_one, n - m, b_in, b_out, track, ctx) do
      concat_dfas(req, opt_rest, b_in, b_out, track, ctx)
    end
  end

  # Builds a single concatenated NFA of `count` copies and determinizes ONCE.
  defp repeat_dfa(_dfa, 0, b_in, _b_out, track, ctx),
    do: {:ok, empty_string_dfa(b_in, track, ctx)}

  defp repeat_dfa(dfa, 1, _b_in, _b_out, _track, _ctx), do: {:ok, dfa}

  defp repeat_dfa(dfa, count, b_in, b_out, track, ctx) do
    {nfa0, id0} = dfa_to_nfa(dfa, 0)

    {edges, prev_accepts, next_id} =
      Enum.reduce(2..count, {nfa0.edges, nfa0.accepts, id0}, fn _, {acc_e, prev_a, cur_id} ->
        {nfa_i, id_i} = dfa_to_nfa(dfa, cur_id)
        merged = Map.merge(acc_e, nfa_i.edges)

        linked =
          Enum.reduce(prev_a, merged, fn a, e ->
            Map.update(e, a, [{:eps, nfa_i.start}], &[{:eps, nfa_i.start} | &1])
          end)

        {linked, nfa_i.accepts, id_i}
      end)

    {accept, final_edges, final_id} = unify_accepts(prev_accepts, edges, next_id)
    nfa = %{start: nfa0.start, accept: accept, edges: final_edges, next_id: final_id}
    with {:ok, res} <- nfa_to_dfa(nfa, ctx, b_in, b_out, track), do: prune_dfa(res)
  end

  defp dfa_to_nfa(dfa, offset) do
    state_ids =
      dfa.transitions
      |> Map.keys()
      |> Enum.concat(MapSet.to_list(dfa.accepts))
      |> Enum.concat([dfa.start])
      |> Enum.uniq()

    max_s = Enum.max(state_ids)

    edges =
      Enum.reduce(dfa.transitions, %{}, fn {from, trans}, acc ->
        nfa_edges =
          Enum.map(trans, fn {m_idx, to} ->
            {:chars, elem(dfa.minterms, m_idx), to + offset}
          end)

        Map.put(acc, from + offset, nfa_edges)
      end)

    accepts = MapSet.new(dfa.accepts, &(&1 + offset))
    {%{start: dfa.start + offset, accepts: accepts, edges: edges}, offset + max_s + 1}
  end

  defp unify_accepts(accepts, edges, next_id) do
    accept = next_id

    edges =
      Enum.reduce(accepts, edges, fn a, acc ->
        Map.update(acc, a, [{:eps, accept}], &[{:eps, accept} | &1])
      end)

    {accept, edges, next_id + 1}
  end

  # Reverse BFS from accepting states to prune dead states and compute shortest distance to accept
  defp prune_dfa(dfa) do
    rev_adj = build_reverse_adj(dfa.transitions)
    init_dist = Map.new(dfa.accepts, &{&1, 0})
    queue = :queue.from_list(MapSet.to_list(dfa.accepts))
    min_dist = reverse_bfs(queue, init_dist, rev_adj)

    if Map.has_key?(min_dist, dfa.start) do
      live_transitions =
        dfa.transitions
        |> Enum.filter(fn {s, _} -> Map.has_key?(min_dist, s) end)
        |> Map.new(fn {s, edges} ->
          sorted =
            edges
            |> Enum.filter(fn {_m, to} -> Map.has_key?(min_dist, to) end)
            |> Enum.sort_by(fn {_m, to} -> Map.fetch!(min_dist, to) end)

          {s, sorted}
        end)

      live_accepts = MapSet.filter(dfa.accepts, &Map.has_key?(min_dist, &1))

      live_meta =
        dfa.state_meta
        |> Enum.filter(fn {s, _} -> Map.has_key?(min_dist, s) end)
        |> Map.new()

      {:ok,
       %{
         dfa
         | transitions: live_transitions,
           accepts: live_accepts,
           min_dist: min_dist,
           state_meta: live_meta
       }}
    else
      {:error, :unsatisfiable}
    end
  end

  defp build_reverse_adj(transitions) do
    Enum.reduce(transitions, %{}, fn {from, edges}, acc ->
      Enum.reduce(edges, acc, fn {_m_idx, to}, inner ->
        Map.update(inner, to, [from], &[from | &1])
      end)
    end)
  end

  defp reverse_bfs(queue, dist, rev_adj) do
    case :queue.out(queue) do
      {:empty, _} ->
        dist

      {{:value, s}, rest_q} ->
        d = Map.fetch!(dist, s) + 1

        {next_q, next_dist} =
          rev_adj
          |> Map.get(s, [])
          |> Enum.reduce({rest_q, dist}, fn prev, {q, dm} ->
            if Map.has_key?(dm, prev) do
              {q, dm}
            else
              {:queue.in(prev, q), Map.put(dm, prev, d)}
            end
          end)

        reverse_bfs(next_q, next_dist, rev_adj)
    end
  end

  defp to_transition_maps(transitions) do
    Map.new(transitions, fn {s, edges} -> {s, Map.new(edges)} end)
  end

  # AST flag & structural inspection helpers

  defp merge_flags(a, b) do
    %{
      wb?: a.wb? or b.wb?,
      bol?: a.bol? or b.bol?,
      eol?: a.eol? or b.eol?,
      bos?: a.bos? or b.bos?,
      eos?: a.eos? or b.eos?,
      ms?: a.ms? or b.ms?
    }
  end

  defp any_flag?(f), do: f.wb? or f.bol? or f.eol? or f.bos? or f.eos? or f.ms?

  defp detect_ast_start_flags(:string_start, _opts), do: %{@empty_flags | bos?: true}

  defp detect_ast_start_flags(:line_start, opts) do
    if :multiline in opts[:regex_opts] do
      %{@empty_flags | bol?: true}
    else
      %{@empty_flags | bos?: true}
    end
  end

  defp detect_ast_start_flags(tok, _opts) when tok in [:word_boundary, :non_word_boundary],
    do: %{@empty_flags | wb?: true}

  defp detect_ast_start_flags(:match_start, _opts), do: %{@empty_flags | ms?: true}

  defp detect_ast_start_flags({:concat, parts}, opts),
    do: Enum.reduce(parts, @empty_flags, &merge_flags(detect_ast_start_flags(&1, opts), &2))

  defp detect_ast_start_flags({:union, branches}, opts),
    do: Enum.reduce(branches, @empty_flags, &merge_flags(detect_ast_start_flags(&1, opts), &2))

  defp detect_ast_start_flags({:quantifier, _, _, sub}, opts),
    do: detect_ast_start_flags(sub, opts)

  defp detect_ast_start_flags({:capture, _, sub}, opts), do: detect_ast_start_flags(sub, opts)

  defp detect_ast_start_flags({:scoped_flags, on, off, sub}, opts),
    do: detect_ast_start_flags(sub, CharClass.apply_flags(opts, on, off))

  defp detect_ast_start_flags({:lookahead, _, sub}, opts), do: detect_ast_start_flags(sub, opts)
  defp detect_ast_start_flags({:lookbehind, _, sub}, opts), do: detect_ast_start_flags(sub, opts)
  defp detect_ast_start_flags(_, _opts), do: @empty_flags

  defp detect_ast_end_flags(:string_end, _opts), do: %{@empty_flags | eos?: true}

  defp detect_ast_end_flags(:line_end, opts) do
    if :multiline in opts[:regex_opts] do
      %{@empty_flags | eol?: true}
    else
      %{@empty_flags | eos?: true}
    end
  end

  defp detect_ast_end_flags(tok, _opts) when tok in [:word_boundary, :non_word_boundary],
    do: %{@empty_flags | wb?: true}

  defp detect_ast_end_flags(:match_start, _opts), do: %{@empty_flags | ms?: true}

  defp detect_ast_end_flags({:concat, parts}, opts),
    do: Enum.reduce(parts, @empty_flags, &merge_flags(detect_ast_end_flags(&1, opts), &2))

  defp detect_ast_end_flags({:union, branches}, opts),
    do: Enum.reduce(branches, @empty_flags, &merge_flags(detect_ast_end_flags(&1, opts), &2))

  defp detect_ast_end_flags({:quantifier, _, _, sub}, opts), do: detect_ast_end_flags(sub, opts)
  defp detect_ast_end_flags({:capture, _, sub}, opts), do: detect_ast_end_flags(sub, opts)

  defp detect_ast_end_flags({:scoped_flags, on, off, sub}, opts),
    do: detect_ast_end_flags(sub, CharClass.apply_flags(opts, on, off))

  defp detect_ast_end_flags({:lookahead, _, sub}, opts), do: detect_ast_end_flags(sub, opts)
  defp detect_ast_end_flags({:lookbehind, _, sub}, opts), do: detect_ast_end_flags(sub, opts)
  defp detect_ast_end_flags(_, _opts), do: @empty_flags

  defp lookaround_node?({:lookahead, :positive, _}), do: true
  defp lookaround_node?({:lookbehind, :positive, _}), do: true
  defp lookaround_node?(_), do: false

  defp has_lookaround?({:lookahead, :positive, _}), do: true
  defp has_lookaround?({:lookbehind, :positive, _}), do: true
  defp has_lookaround?({:concat, parts}), do: Enum.any?(parts, &has_lookaround?/1)
  defp has_lookaround?({:union, branches}), do: Enum.any?(branches, &has_lookaround?/1)
  defp has_lookaround?({:quantifier, _, _, sub}), do: has_lookaround?(sub)
  defp has_lookaround?({:capture, _, sub}), do: has_lookaround?(sub)
  defp has_lookaround?({:scoped_flags, _, _, sub}), do: has_lookaround?(sub)
  defp has_lookaround?(_), do: false

  defp has_backref?({:backref, _}), do: true
  defp has_backref?({:concat, parts}), do: Enum.any?(parts, &has_backref?/1)
  defp has_backref?({:union, branches}), do: Enum.any?(branches, &has_backref?/1)
  defp has_backref?({:quantifier, _, _, sub}), do: has_backref?(sub)
  defp has_backref?({:capture, _, sub}), do: has_backref?(sub)
  defp has_backref?({:scoped_flags, _, _, sub}), do: has_backref?(sub)
  defp has_backref?({:lookahead, _, sub}), do: has_backref?(sub)
  defp has_backref?({:lookbehind, _, sub}), do: has_backref?(sub)
  defp has_backref?(_), do: false

  defp rebuild_concat_ast([]), do: :empty
  defp rebuild_concat_ast([single]), do: single
  defp rebuild_concat_ast(many), do: {:concat, many}
end
