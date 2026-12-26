defmodule MoreStreamData.RegexGen.Automaton do
  @moduledoc false

  alias MoreStreamData.RegexGen.{CharClass, IntervalSet}

  @max_dfa_states 4_096
  @max_repeat_unroll 200

  @type dfa :: %{
          start: non_neg_integer(),
          accepts: MapSet.t(non_neg_integer()),
          transitions: %{non_neg_integer() => [{non_neg_integer(), non_neg_integer()}]},
          minterms: tuple(),
          min_dist: %{non_neg_integer() => non_neg_integer()}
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

      with {:ok, raw_minterms} <- collect_minterms(ast, opts, univ),
           minterms = List.to_tuple(raw_minterms),
           ctx = build_ctx(opts, univ, minterms),
           {:ok, dfa} <- compile_ast(ast, opts, anchored_start?, anchored_end?, ctx) do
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

    StreamData.sized(fn size ->
      budget = if(is_nil(max_length), do: min_len + size, else: max_length)
      walk_dfa(dfa, dfa.start, budget, [])
    end)
  end

  defp walk_dfa(dfa, state, budget, acc) do
    accepting? = MapSet.member?(dfa.accepts, state)

    valid_edges =
      dfa.transitions
      |> Map.get(state, [])
      |> Enum.filter(fn {_m_idx, next_s} ->
        Map.fetch!(dfa.min_dist, next_s) <= budget - 1
      end)
      |> Enum.sort_by(fn {_m_idx, next_s} -> Map.fetch!(dfa.min_dist, next_s) end)

    cond do
      valid_edges == [] or budget <= 0 ->
        StreamData.constant(Enum.reverse(acc))

      accepting? ->
        stop_gen = StreamData.constant(Enum.reverse(acc))
        step_gen = choose_edge(dfa, valid_edges, budget, acc)
        StreamData.frequency([{1, stop_gen}, {3, step_gen}])

      true ->
        choose_edge(dfa, valid_edges, budget, acc)
    end
  end

  defp choose_edge(dfa, valid_edges, budget, acc) do
    valid_edges
    |> Enum.map(fn {m_idx, next_s} ->
      char_gen = dfa.minterms |> elem(m_idx) |> IntervalSet.to_stream_data()

      StreamData.bind(char_gen, fn cp ->
        walk_dfa(dfa, next_s, budget - 1, [cp | acc])
      end)
    end)
    |> StreamData.one_of()
  end

  # Minterm collection

  defp collect_minterms(ast, opts, univ) do
    sets = [
      univ,
      CharClass.word_set_raw(opts) |> IntervalSet.intersection(univ),
      CharClass.newline_excluded(opts) |> IntervalSet.intersection(univ)
      | collect_ast_sets(ast, opts)
    ]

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

  defp collect_ast_sets(node, opts) do
    [CharClass.resolve(node, opts)]
  end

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
    count = tuple_size(minterms)

    m_word =
      for i <- 0..(count - 1) do
        [{lo, _} | _] = elem(minterms, i)
        IntervalSet.member?(word_raw, lo)
      end
      |> List.to_tuple()

    m_nl =
      for i <- 0..(count - 1) do
        [{lo, _} | _] = elem(minterms, i)
        IntervalSet.member?(nl_raw, lo)
      end
      |> List.to_tuple()

    %{
      univ: univ,
      minterms: minterms,
      m_count: count,
      m_word: m_word,
      m_nl: m_nl
    }
  end

  # Recursive AST -> DFA compilation (handles lookahead/lookbehind via product intersection)

  defp compile_ast({:scoped_flags, on, off, sub}, opts, anc_s, anc_e, ctx) do
    compile_ast(sub, CharClass.apply_flags(opts, on, off), anc_s, anc_e, ctx)
  end

  defp compile_ast({:capture, _idx, sub}, opts, anc_s, anc_e, ctx) do
    compile_ast(sub, opts, anc_s, anc_e, ctx)
  end

  defp compile_ast({:union, branches}, opts, anc_s, anc_e, ctx) do
    if Enum.any?(branches, &has_lookaround?/1) do
      compile_union_dfas(branches, opts, anc_s, anc_e, ctx)
    else
      compile_plain_nfa_to_dfa({:union, branches}, opts, ctx)
    end
  end

  defp compile_ast({:concat, parts}, opts, anc_s, anc_e, ctx) do
    if Enum.any?(parts, &has_lookaround?/1) do
      compile_concat_with_lookarounds(parts, opts, anc_s, anc_e, ctx)
    else
      compile_plain_nfa_to_dfa({:concat, parts}, opts, ctx)
    end
  end

  defp compile_ast({:lookahead, :positive, sub}, opts, anc_s, anc_e, ctx) do
    compile_concat_with_lookarounds([{:lookahead, :positive, sub}], opts, anc_s, anc_e, ctx)
  end

  defp compile_ast({:lookbehind, :positive, sub}, opts, anc_s, anc_e, ctx) do
    compile_concat_with_lookarounds([{:lookbehind, :positive, sub}], opts, anc_s, anc_e, ctx)
  end

  defp compile_ast({:quantifier, q, _mode, sub} = ast, opts, _anc_s, _anc_e, ctx) do
    if has_lookaround?(sub) do
      with {:ok, sub_dfa} <- compile_ast(sub, opts, false, false, ctx) do
        quantify_dfa(sub_dfa, q, ctx)
      end
    else
      compile_plain_nfa_to_dfa(ast, opts, ctx)
    end
  end

  defp compile_ast(ast, opts, _anc_s, _anc_e, ctx) do
    compile_plain_nfa_to_dfa(ast, opts, ctx)
  end

  defp compile_union_dfas(branches, opts, anc_s, anc_e, ctx) do
    results =
      Enum.reduce_while(branches, {:ok, []}, fn branch, {:ok, acc} ->
        case compile_ast(branch, opts, anc_s, anc_e, ctx) do
          {:ok, dfa} -> {:cont, {:ok, [dfa | acc]}}
          {:error, :unsatisfiable} -> {:cont, {:ok, acc}}
          {:error, :too_complex} -> {:halt, {:error, :too_complex}}
        end
      end)

    case results do
      {:error, reason} -> {:error, reason}
      {:ok, []} -> {:error, :unsatisfiable}
      {:ok, [single]} -> {:ok, single}
      {:ok, many} -> union_dfas(Enum.reverse(many), ctx)
    end
  end

  defp compile_concat_with_lookarounds(parts, opts, anc_s, anc_e, ctx) do
    idx = Enum.find_index(parts, &lookaround_node?/1)

    case idx do
      nil ->
        # Lookaround is nested inside one of the parts (e.g., inside a union or quantifier)
        compile_parts_dfas(parts, opts, anc_s, anc_e, ctx)

      i ->
        {left, [la_node | right]} = Enum.split(parts, i)
        compile_split_lookaround(la_node, left, right, opts, anc_s, anc_e, ctx)
    end
  end

  defp compile_split_lookaround(
         {:lookahead, :positive, sub},
         left,
         right,
         opts,
         anc_s,
         anc_e,
         ctx
       ) do
    right_anc_s = anc_s and zero_width_only?(left)
    right_anc_e = anc_e or ends_with_end_anchor?(right, opts)
    sub_anc_e = ends_with_end_anchor?([sub], opts)

    sub_ext_ast =
      if(sub_anc_e, do: sub, else: {:concat, [sub, {:quantifier, :star, :greedy, :sigma}]})

    with {:ok, dfa_r} <- compile_parts_list(right, opts, right_anc_s, right_anc_e, ctx),
         {:ok, dfa_a_ext} <- compile_ast(sub_ext_ast, opts, right_anc_s, right_anc_e, ctx),
         {:ok, constrained_r} <-
           constrain_lookahead(dfa_r, sub, dfa_a_ext, right_anc_s, right_anc_e, opts, ctx) do
      prepend_left(left, constrained_r, opts, anc_s, ctx)
    end
  end

  defp compile_split_lookaround(
         {:lookbehind, :positive, sub},
         left,
         right,
         opts,
         anc_s,
         anc_e,
         ctx
       ) do
    left_anc_s = anc_s or starts_with_start_anchor?(left, opts)
    left_anc_e = anc_e and zero_width_only?(right)
    sub_anc_s = starts_with_start_anchor?([sub], opts)

    sub_ext_ast =
      if(sub_anc_s, do: sub, else: {:concat, [{:quantifier, :star, :greedy, :sigma}, sub]})

    with {:ok, dfa_p} <- compile_parts_list(left, opts, left_anc_s, left_anc_e, ctx),
         {:ok, dfa_l_ext} <- compile_ast(sub_ext_ast, opts, left_anc_s, left_anc_e, ctx),
         {:ok, constrained_l} <-
           constrain_lookbehind(dfa_p, sub, dfa_l_ext, left_anc_s, left_anc_e, opts, ctx) do
      append_right(constrained_l, right, opts, anc_e, ctx)
    end
  end

  defp constrain_lookahead(dfa_r, _sub, dfa_a_ext, _anc_s, true, _opts, _ctx) do
    intersect_dfa(dfa_r, dfa_a_ext)
  end

  defp constrain_lookahead(dfa_r, sub, dfa_a_ext, anc_s, false, opts, ctx) do
    with {:ok, dfa_a} <- compile_ast(sub, opts, anc_s, false, ctx),
         {:ok, dfa_r_ext} <- concat_dfas(dfa_r, sigma_star_dfa(ctx), ctx),
         {:ok, branch1} <- intersect_or_empty(dfa_r, dfa_a_ext),
         {:ok, branch2} <- intersect_or_empty(dfa_r_ext, dfa_a) do
      union_non_empty(branch1, branch2, ctx)
    end
  end

  defp constrain_lookbehind(dfa_p, _sub, dfa_l_ext, true, _anc_e, _opts, _ctx) do
    intersect_dfa(dfa_p, dfa_l_ext)
  end

  defp constrain_lookbehind(dfa_p, sub, dfa_l_ext, false, anc_e, opts, ctx) do
    with {:ok, dfa_l} <- compile_ast(sub, opts, false, anc_e, ctx),
         {:ok, dfa_p_ext} <- concat_dfas(sigma_star_dfa(ctx), dfa_p, ctx),
         {:ok, branch1} <- intersect_or_empty(dfa_p, dfa_l_ext),
         {:ok, branch2} <- intersect_or_empty(dfa_p_ext, dfa_l) do
      union_non_empty(branch1, branch2, ctx)
    end
  end

  defp prepend_left([], dfa_r, _opts, _anc_s, _ctx), do: {:ok, dfa_r}

  defp prepend_left(left, dfa_r, opts, anc_s, ctx) do
    if zero_width_only?(left) do
      {:ok, dfa_r}
    else
      with {:ok, dfa_l} <- compile_parts_list(left, opts, anc_s, false, ctx) do
        concat_dfas(dfa_l, dfa_r, ctx)
      end
    end
  end

  defp append_right(dfa_l, [], _opts, _anc_e, _ctx), do: {:ok, dfa_l}

  defp append_right(dfa_l, right, opts, anc_e, ctx) do
    if zero_width_only?(right) do
      {:ok, dfa_l}
    else
      with {:ok, dfa_r} <- compile_parts_list(right, opts, false, anc_e, ctx) do
        concat_dfas(dfa_l, dfa_r, ctx)
      end
    end
  end

  defp compile_parts_list([], _opts, _anc_s, _anc_e, ctx), do: {:ok, empty_string_dfa(ctx)}

  defp compile_parts_list([single], opts, anc_s, anc_e, ctx),
    do: compile_ast(single, opts, anc_s, anc_e, ctx)

  defp compile_parts_list(parts, opts, anc_s, anc_e, ctx) do
    compile_ast({:concat, parts}, opts, anc_s, anc_e, ctx)
  end

  defp compile_parts_dfas(parts, opts, anc_s, anc_e, ctx) do
    total = length(parts)

    parts
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, empty_string_dfa(ctx)}, fn {part, idx}, {:ok, acc_dfa} ->
      p_anc_s = anc_s and idx == 0
      p_anc_e = anc_e and idx == total - 1

      with {:ok, part_dfa} <- compile_ast(part, opts, p_anc_s, p_anc_e, ctx),
           {:ok, merged} <- concat_dfas(acc_dfa, part_dfa, ctx) do
        {:cont, {:ok, merged}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # NFA construction (for lookaround-free AST subtrees)

  defp compile_plain_nfa_to_dfa(ast, opts, ctx) do
    with {:ok, nfa} <- build_nfa(ast, opts) do
      nfa_to_dfa(nfa, ctx)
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

  defp thompson(:string_end_or_newline, opts, st) do
    newlines =
      opts
      |> CharClass.line_breaks()
      |> Enum.map(&{:literal, String.to_charlist(&1)})

    opt_nl = {:union, [:empty | newlines]}
    thompson({:concat, [opt_nl, :string_end]}, opts, st)
  end

  defp thompson({:capture, _idx, sub}, opts, st), do: thompson(sub, opts, st)

  defp thompson({:scoped_flags, on, off, sub}, opts, st) do
    thompson(sub, CharClass.apply_flags(opts, on, off), st)
  end

  defp thompson({:concat, parts}, opts, st) do
    thompson_concat(parts, opts, st)
  end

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

  # Subset construction: NFA -> Symbolic DFA with exact zero-width guard handling

  defp nfa_to_dfa(nfa, ctx) do
    flags = detect_nfa_guards(nfa.edges)
    start_key = make_macro_key(nfa, MapSet.new([nfa.start]), true, false, true, flags)

    env = %{nfa: nfa, ctx: ctx, flags: flags}
    state_map = %{start_key => 0}
    queue = :queue.from_list([{start_key, 0}])
    bfs_determinize(queue, state_map, %{}, MapSet.new(), 1, env)
  end

  defp detect_nfa_guards(edges) do
    all_edges = edges |> Map.values() |> List.flatten()

    %{
      wb?: Enum.any?(all_edges, &(elem(&1, 0) in [:wb, :nwb])),
      bol?: Enum.any?(all_edges, &(elem(&1, 0) == :bol)),
      eol?: Enum.any?(all_edges, &(elem(&1, 0) == :eol)),
      bos?: Enum.any?(all_edges, &(elem(&1, 0) == :bos)),
      eos?: Enum.any?(all_edges, &(elem(&1, 0) == :eos))
    }
  end

  defp make_macro_key(nfa, states, at_start?, prev_word?, prev_nl?, flags) do
    closed = backward_closure(nfa.edges, states, at_start?, prev_nl?)

    {
      closed,
      if(flags.bos?, do: at_start?, else: nil),
      if(flags.wb?, do: prev_word?, else: nil),
      if(flags.bol?, do: prev_nl?, else: nil)
    }
  end

  # Epsilon + backward-looking guard closure (:eps, :bos, :bol)
  defp backward_closure(edges, states, at_start?, prev_nl?) do
    closure_loop(MapSet.to_list(states), states, edges, fn
      {:eps, to} -> to
      {:bos, to} when at_start? -> to
      {:bol, to} when prev_nl? -> to
      _ -> nil
    end)
  end

  # Forward-looking guard closure before consuming a char with (next_word?, next_nl?)
  defp forward_char_closure(edges, states, at_start?, prev_word?, prev_nl?, next_word?, next_nl?) do
    closure_loop(MapSet.to_list(states), states, edges, fn
      {:eps, to} -> to
      {:bos, to} when at_start? -> to
      {:bol, to} when prev_nl? -> to
      {:eol, to} when next_nl? -> to
      {:wb, to} when prev_word? != next_word? -> to
      {:nwb, to} when prev_word? == next_word? -> to
      _ -> nil
    end)
  end

  # End-of-string guard closure for acceptance check (next_word? = false, at_eos = true)
  defp end_of_string_closure(edges, states, at_start?, prev_word?, prev_nl?) do
    closure_loop(MapSet.to_list(states), states, edges, fn
      {:eps, to} -> to
      {:bos, to} when at_start? -> to
      {:bol, to} when prev_nl? -> to
      {:eol, to} -> to
      {:eos, to} -> to
      {:wb, to} when prev_word? -> to
      {:nwb, to} when not prev_word? -> to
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

  defp bfs_determinize(queue, state_map, transitions, accepts, next_id, env) do
    case :queue.out(queue) do
      {:empty, _} ->
        {:ok,
         %{
           start: 0,
           accepts: accepts,
           transitions: transitions,
           minterms: env.ctx.minterms,
           min_dist: %{}
         }}

      {{:value, {key, id}}, rest_q} ->
        accepts = maybe_mark_accept(accepts, id, key, env.nfa)
        step_result = expand_dfa_state(key, id, rest_q, state_map, transitions, next_id, env)

        case step_result do
          {:ok, q2, map2, trans2, id2} ->
            bfs_determinize(q2, map2, trans2, accepts, id2, env)

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp maybe_mark_accept(accepts, id, {states, at_s, prev_w, prev_nl}, nfa) do
    end_states =
      end_of_string_closure(nfa.edges, states, at_s == true, prev_w == true, prev_nl == true)

    if MapSet.member?(end_states, nfa.accept), do: MapSet.put(accepts, id), else: accepts
  end

  defp expand_dfa_state(
         {states, at_s, prev_w, prev_nl},
         id,
         queue,
         state_map,
         transitions,
         next_id,
         env
       ) do
    %{nfa: nfa, ctx: ctx, flags: flags} = env

    Enum.reduce_while(0..(ctx.m_count - 1), {:ok, queue, state_map, [], next_id}, fn m_idx,
                                                                                     {:ok, q, sm,
                                                                                      edges, nid} ->
      next_w = elem(ctx.m_word, m_idx)
      next_nl = elem(ctx.m_nl, m_idx)
      [{rep_cp, _} | _] = elem(ctx.minterms, m_idx)

      pre =
        forward_char_closure(
          nfa.edges,
          states,
          at_s == true,
          prev_w == true,
          prev_nl == true,
          next_w,
          next_nl
        )

      moved = move_on_cp(nfa.edges, pre, rep_cp)

      if MapSet.size(moved) == 0 do
        {:cont, {:ok, q, sm, edges, nid}}
      else
        next_key = make_macro_key(nfa, moved, false, next_w, next_nl, flags)
        register_dfa_transition(next_key, m_idx, q, sm, edges, nid)
      end
    end)
    |> case do
      {:ok, q2, sm2, edges, nid2} ->
        {:ok, q2, sm2, Map.put(transitions, id, Enum.reverse(edges)), nid2}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp register_dfa_transition(next_key, m_idx, q, sm, edges, nid) do
    case Map.fetch(sm, next_key) do
      {:ok, existing_id} ->
        {:cont, {:ok, q, sm, [{m_idx, existing_id} | edges], nid}}

      :error when nid >= @max_dfa_states ->
        {:halt, {:error, :too_complex}}

      :error ->
        {:cont,
         {:ok, :queue.in({next_key, nid}, q), Map.put(sm, next_key, nid), [{m_idx, nid} | edges],
          nid + 1}}
    end
  end

  defp move_on_cp(edges, states, cp) do
    Enum.reduce(states, MapSet.new(), fn s, acc ->
      edges
      |> Map.get(s, [])
      |> Enum.reduce(acc, fn
        {:chars, set, target}, a ->
          if IntervalSet.member?(set, cp), do: MapSet.put(a, target), else: a

        _, a ->
          a
      end)
    end)
  end

  # DFA Algebra: intersection, union, concatenation, quantification, pruning

  defp empty_string_dfa(ctx) do
    %{
      start: 0,
      accepts: MapSet.new([0]),
      transitions: %{0 => []},
      minterms: ctx.minterms,
      min_dist: %{0 => 0}
    }
  end

  defp sigma_star_dfa(ctx) do
    edges = for i <- 0..(ctx.m_count - 1), do: {i, 0}

    %{
      start: 0,
      accepts: MapSet.new([0]),
      transitions: %{0 => edges},
      minterms: ctx.minterms,
      min_dist: %{0 => 0}
    }
  end

  defp intersect_or_empty(dfa1, dfa2) do
    case intersect_dfa(dfa1, dfa2) do
      {:ok, dfa} -> {:ok, dfa}
      {:error, :unsatisfiable} -> {:ok, :empty}
      {:error, :too_complex} -> {:error, :too_complex}
    end
  end

  defp union_non_empty(:empty, :empty, _ctx), do: {:error, :unsatisfiable}
  defp union_non_empty(:empty, dfa, _ctx), do: {:ok, dfa}
  defp union_non_empty(dfa, :empty, _ctx), do: {:ok, dfa}
  defp union_non_empty(dfa1, dfa2, ctx), do: union_dfas([dfa1, dfa2], ctx)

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

    with {:ok, raw} <- bfs_product(queue, state_map, %{}, MapSet.new(), 1, env) do
      prune_dfa(raw)
    end
  end

  defp bfs_product(queue, state_map, transitions, accepts, next_id, env) do
    case :queue.out(queue) do
      {:empty, _} ->
        {:ok,
         %{
           start: 0,
           accepts: accepts,
           transitions: transitions,
           minterms: env.dfa1.minterms,
           min_dist: %{}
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

        case expand_product_edges(m1, m2, rest_q, state_map, next_id) do
          {:ok, q2, sm2, edges, nid2} ->
            bfs_product(q2, sm2, Map.put(transitions, id, edges), accepts, nid2, env)

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp expand_product_edges(m1, m2, queue, state_map, next_id) do
    Enum.reduce_while(m1, {:ok, queue, state_map, [], next_id}, fn {m_idx, n1},
                                                                   {:ok, q, sm, edges, nid} ->
      case Map.fetch(m2, m_idx) do
        {:ok, n2} ->
          register_dfa_transition({n1, n2}, m_idx, q, sm, edges, nid)

        :error ->
          {:cont, {:ok, q, sm, edges, nid}}
      end
    end)
  end

  defp concat_dfas(dfa1, dfa2, ctx) do
    {nfa1, next_id} = dfa_to_nfa(dfa1, 0)
    {nfa2, final_id} = dfa_to_nfa(dfa2, next_id)

    edges =
      Map.merge(nfa1.edges, nfa2.edges)
      |> then(fn e ->
        Enum.reduce(nfa1.accepts, e, fn a, acc ->
          Map.update(acc, a, [{:eps, nfa2.start}], &[{:eps, nfa2.start} | &1])
        end)
      end)

    {accept, edges, final_id} = unify_accepts(nfa2.accepts, edges, final_id)
    nfa = %{start: nfa1.start, accept: accept, edges: edges, next_id: final_id}

    with {:ok, dfa} <- nfa_to_dfa(nfa, ctx) do
      prune_dfa(dfa)
    end
  end

  defp union_dfas(dfas, ctx) do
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

    with {:ok, dfa} <- nfa_to_dfa(nfa, ctx) do
      prune_dfa(dfa)
    end
  end

  defp quantify_dfa(dfa, :star, ctx) do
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
    with {:ok, res} <- nfa_to_dfa(nfa, ctx), do: prune_dfa(res)
  end

  defp quantify_dfa(dfa, :plus, ctx) do
    with {:ok, star} <- quantify_dfa(dfa, :star, ctx), do: concat_dfas(dfa, star, ctx)
  end

  defp quantify_dfa(dfa, :question, ctx) do
    union_dfas([empty_string_dfa(ctx), dfa], ctx)
  end

  defp quantify_dfa(_dfa, {m, nil}, _ctx) when m > @max_repeat_unroll, do: {:error, :too_complex}

  defp quantify_dfa(_dfa, {_m, n}, _ctx) when is_integer(n) and n > @max_repeat_unroll,
    do: {:error, :too_complex}

  defp quantify_dfa(dfa, {m, nil}, ctx) do
    with {:ok, req} <- repeat_dfa(dfa, m, ctx),
         {:ok, star} <- quantify_dfa(dfa, :star, ctx) do
      concat_dfas(req, star, ctx)
    end
  end

  defp quantify_dfa(dfa, {m, n}, ctx) do
    with {:ok, req} <- repeat_dfa(dfa, m, ctx),
         {:ok, opt_one} <- quantify_dfa(dfa, :question, ctx),
         {:ok, opt_rest} <- repeat_dfa(opt_one, n - m, ctx) do
      concat_dfas(req, opt_rest, ctx)
    end
  end

  defp repeat_dfa(_dfa, 0, ctx), do: {:ok, empty_string_dfa(ctx)}
  defp repeat_dfa(dfa, 1, _ctx), do: {:ok, dfa}

  defp repeat_dfa(dfa, count, ctx) do
    Enum.reduce_while(2..count, {:ok, dfa}, fn _, {:ok, acc} ->
      case concat_dfas(acc, dfa, ctx) do
        {:ok, next} -> {:cont, {:ok, next}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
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
          {s, Enum.filter(edges, fn {_m, to} -> Map.has_key?(min_dist, to) end)}
        end)

      live_accepts = MapSet.filter(dfa.accepts, &Map.has_key?(min_dist, &1))

      {:ok, %{dfa | transitions: live_transitions, accepts: live_accepts, min_dist: min_dist}}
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

  # AST inspection helpers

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

  defp zero_width_only?(parts) do
    Enum.all?(parts, fn
      d
      when d in [
             :empty,
             :line_start,
             :line_end,
             :string_start,
             :string_end,
             :string_end_or_newline
           ] ->
        true

      _ ->
        false
    end)
  end

  defp starts_with_start_anchor?([], _opts), do: false
  defp starts_with_start_anchor?([:string_start | _], _opts), do: true
  defp starts_with_start_anchor?([:line_start | _], opts), do: :multiline not in opts[:regex_opts]

  defp starts_with_start_anchor?([{:concat, parts} | _], opts),
    do: starts_with_start_anchor?(parts, opts)

  defp starts_with_start_anchor?([{:capture, _, sub} | _], opts),
    do: starts_with_start_anchor?([sub], opts)

  defp starts_with_start_anchor?([{:scoped_flags, on, off, sub} | _], opts) do
    starts_with_start_anchor?([sub], CharClass.apply_flags(opts, on, off))
  end

  defp starts_with_start_anchor?(_, _opts), do: false

  defp ends_with_end_anchor?([], _opts), do: false

  defp ends_with_end_anchor?(parts, opts) when is_list(parts) do
    case List.last(parts) do
      :string_end ->
        true

      :string_end_or_newline ->
        true

      :line_end ->
        :multiline not in opts[:regex_opts]

      {:concat, inner} ->
        ends_with_end_anchor?(inner, opts)

      {:capture, _, sub} ->
        ends_with_end_anchor?([sub], opts)

      {:scoped_flags, on, off, sub} ->
        ends_with_end_anchor?([sub], CharClass.apply_flags(opts, on, off))

      _ ->
        false
    end
  end
end
