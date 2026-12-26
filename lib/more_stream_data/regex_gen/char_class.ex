defmodule MoreStreamData.RegexGen.CharClass do
  @moduledoc false

  alias MoreStreamData.Exceptions.UnsupportedToken
  alias MoreStreamData.RegexGen.{IntervalSet, Unicode}

  @ascii_digits [{?0, ?9}]
  @ascii_word [{?0, ?9}, {?A, ?Z}, {?_, ?_}, {?a, ?z}]
  @ascii_space [{?\t, ?\r}, {?\s, ?\s}]
  @ascii_blank [{?\t, ?\t}, {?\s, ?\s}]
  @ascii_vertical [{?\n, ?\r}]

  @doc """
  Returns the active universe `IntervalSet` for the given options.
  """
  @spec universe(Keyword.t()) :: IntervalSet.t()
  def universe(opts) do
    unicode? = :unicode in opts[:regex_opts]
    base = Unicode.universe(opts[:character_set], unicode?)

    case opts[:alphabet] do
      nil -> base
      alphabet_set -> IntervalSet.intersection(base, alphabet_set)
    end
  end

  @doc """
  Applies scoped inline flags (`on` / `off`) to `opts[:regex_opts]`.
  """
  @spec apply_flags(Keyword.t(), [atom()], [atom()]) :: Keyword.t()
  def apply_flags(opts, on, off) do
    current = opts[:regex_opts]
    updated = ((current -- off) ++ on) |> Enum.uniq()
    Keyword.put(opts, :regex_opts, updated)
  end

  @doc """
  Returns the `IntervalSet` of word characters for the active options (without `:alphabet` clamping).
  """
  @spec word_set_raw(Keyword.t()) :: IntervalSet.t()
  def word_set_raw(opts) do
    if :ucp in opts[:regex_opts], do: Unicode.ucp_word(), else: @ascii_word
  end

  @doc """
  Returns whether `cp` is a PCRE2 word character under the active options.
  """
  @spec word_char?(non_neg_integer(), Keyword.t()) :: boolean()
  def word_char?(cp, opts) do
    IntervalSet.member?(word_set_raw(opts), cp)
  end

  @doc """
  Returns the `IntervalSet` of newline codepoints excluded by `.` when `:dotall` is off.
  """
  @spec newline_excluded(Keyword.t()) :: IntervalSet.t()
  def newline_excluded(opts) do
    unicode? = :unicode in opts[:regex_opts]

    case Keyword.get(opts, :newline, :lf) do
      :lf -> [{?\n, ?\n}]
      :cr -> [{?\r, ?\r}]
      :crlf -> [{?\n, ?\n}, {?\r, ?\r}]
      :anycrlf -> [{?\n, ?\n}, {?\r, ?\r}]
      :nul -> [{0, 0}]
      :any when unicode? -> [{?\n, ?\r}, {0x85, 0x85}, {0x2028, 0x2029}]
      :any -> [{?\n, ?\r}]
    end
  end

  @doc """
  Returns the valid line-break strings for `/m` (`^`/`$`) and `\\Z` under the active newline mode.
  """
  @spec line_breaks(Keyword.t()) :: [String.t()]
  def line_breaks(opts) do
    unicode? = :unicode in opts[:regex_opts]

    raw =
      case Keyword.get(opts, :newline, :lf) do
        :lf -> ["\n"]
        :cr -> ["\r"]
        :crlf -> ["\r\n"]
        :anycrlf -> ["\n", "\r", "\r\n"]
        :nul -> [<<0>>]
        :any when unicode? -> ["\n", "\r", "\r\n", "\v", "\f", "\u0085", "\u2028", "\u2029"]
        :any -> ["\n", "\r", "\r\n", "\v", "\f"]
      end

    univ = universe(opts)
    Enum.filter(raw, &string_in_universe?(&1, univ))
  end

  @doc """
  Returns valid generic newline sequences for `\\R`.
  """
  @spec generic_newlines(Keyword.t()) :: [String.t()]
  def generic_newlines(opts) do
    unicode? = :unicode in opts[:regex_opts]

    raw =
      case Keyword.get(opts, :bsr, :unicode) do
        :anycrlf -> ["\r\n", "\n", "\r"]
        :unicode when unicode? -> ["\r\n", "\n", "\r", "\v", "\f", "\u0085", "\u2028", "\u2029"]
        :unicode -> ["\r\n", "\n", "\r", "\v", "\f"]
      end

    univ = universe(opts)
    filtered = Enum.filter(raw, &string_in_universe?(&1, univ))

    if filtered == [] do
      raise ArgumentError, "generic newline \\R matches no characters in active alphabet"
    end

    filtered
  end

  @doc """
  Resolves a single-character AST node to an `IntervalSet`.
  """
  @spec resolve(term(), Keyword.t()) :: IntervalSet.t()
  def resolve(:any_character, opts) do
    univ = universe(opts)

    if :dotall in opts[:regex_opts] do
      univ
    else
      IntervalSet.difference(univ, newline_excluded(opts))
    end
  end

  def resolve({:meta_sequence, kind}, opts) do
    resolve_meta(kind, universe(opts), opts)
  end

  def resolve({:unicode_property, polarity, name}, opts) do
    resolve_unicode_property(polarity, name, universe(opts), opts)
  end

  def resolve({:posix_class, name}, opts) do
    set = Unicode.ucp_posix(name) |> maybe_expand_caseless(opts)
    IntervalSet.intersection(set, universe(opts))
  end

  def resolve({:range, {low, high}}, opts) do
    set = IntervalSet.range(low, high) |> maybe_expand_caseless(opts)
    IntervalSet.intersection(set, universe(opts))
  end

  def resolve({:literal, cp}, opts) when is_integer(cp) do
    set = maybe_expand_caseless(IntervalSet.singleton(cp), opts)

    if :caseless in opts[:regex_opts] do
      inter = IntervalSet.intersection(set, universe(opts))
      if(IntervalSet.empty?(inter), do: set, else: inter)
    else
      set
    end
  end

  def resolve({:character_class, :positive, items}, opts) do
    univ = universe(opts)

    set =
      items
      |> Enum.map(&resolve_class_item(&1, univ, opts))
      |> IntervalSet.union_all()
      |> IntervalSet.intersection(univ)

    if IntervalSet.empty?(set) do
      msg =
        if Enum.all?(items, &match?({:character_class, :negative, _}, &1)) do
          "negative character class matches no characters"
        else
          "character class matches no characters"
        end

      raise ArgumentError, msg
    end

    set
  end

  def resolve({:character_class, :negative, items}, opts) do
    univ = universe(opts)
    excluded = resolve_class_items_raw(items, univ, opts)
    allowed = IntervalSet.difference(univ, excluded)

    if IntervalSet.empty?(allowed) do
      raise ArgumentError, "negative character class matches no characters"
    end

    allowed
  end

  @doc """
  Expands `set` case-insensitively if `:caseless` is active in `opts[:regex_opts]`.
  """
  @spec maybe_expand_caseless(IntervalSet.t(), Keyword.t()) :: IntervalSet.t()
  def maybe_expand_caseless(set, opts) do
    if :caseless in opts[:regex_opts] do
      if :unicode in opts[:regex_opts] do
        Unicode.expand_caseless_unicode(set)
      else
        Unicode.expand_caseless_ascii(set)
      end
    else
      set
    end
  end

  defp resolve_class_items_raw(items, univ, opts) do
    items
    |> Enum.map(&resolve_class_item(&1, univ, opts))
    |> IntervalSet.union_all()
  end

  defp resolve_class_item({:character_class, :negative, inner}, univ, opts) do
    excluded = resolve_class_items_raw(inner, univ, opts)
    IntervalSet.difference(univ, excluded)
  end

  defp resolve_class_item({:meta_sequence, kind}, univ, opts), do: resolve_meta(kind, univ, opts)

  defp resolve_class_item({:unicode_property, polarity, name}, univ, opts) do
    resolve_unicode_property(polarity, name, univ, opts)
  end

  defp resolve_class_item({:posix_class, name}, univ, opts) do
    Unicode.ucp_posix(name) |> maybe_expand_caseless(opts) |> IntervalSet.intersection(univ)
  end

  defp resolve_class_item({:range, {low, high}}, _univ, opts) do
    IntervalSet.range(low, high) |> maybe_expand_caseless(opts)
  end

  defp resolve_class_item({:literal, cp}, _univ, opts) when is_integer(cp) do
    IntervalSet.singleton(cp) |> maybe_expand_caseless(opts)
  end

  defp resolve_meta(:digit, univ, opts) do
    raw = if(:ucp in opts[:regex_opts], do: Unicode.ucp_digit(), else: @ascii_digits)
    IntervalSet.intersection(raw, univ)
  end

  defp resolve_meta(:non_digit, univ, opts) do
    raw = if(:ucp in opts[:regex_opts], do: Unicode.ucp_digit(), else: @ascii_digits)
    IntervalSet.difference(univ, raw)
  end

  defp resolve_meta(:word, univ, opts) do
    IntervalSet.intersection(word_set_raw(opts), univ)
  end

  defp resolve_meta(:non_word, univ, opts) do
    IntervalSet.difference(univ, word_set_raw(opts))
  end

  defp resolve_meta(:space, univ, opts) do
    raw = if(:ucp in opts[:regex_opts], do: Unicode.ucp_space(), else: @ascii_space)
    IntervalSet.intersection(raw, univ)
  end

  defp resolve_meta(:non_space, univ, opts) do
    raw = if(:ucp in opts[:regex_opts], do: Unicode.ucp_space(), else: @ascii_space)
    IntervalSet.difference(univ, raw)
  end

  defp resolve_meta(:blank, univ, opts) do
    raw = if(:unicode in opts[:regex_opts], do: Unicode.unicode_blank(), else: @ascii_blank)
    IntervalSet.intersection(raw, univ)
  end

  defp resolve_meta(:non_blank, univ, opts) do
    raw = if(:unicode in opts[:regex_opts], do: Unicode.unicode_blank(), else: @ascii_blank)
    IntervalSet.difference(univ, raw)
  end

  defp resolve_meta(:vertical_space, univ, opts) do
    raw =
      if(:unicode in opts[:regex_opts],
        do: Unicode.unicode_vertical_space(),
        else: @ascii_vertical
      )

    IntervalSet.intersection(raw, univ)
  end

  defp resolve_meta(:non_vertical_space, univ, opts) do
    raw =
      if(:unicode in opts[:regex_opts],
        do: Unicode.unicode_vertical_space(),
        else: @ascii_vertical
      )

    IntervalSet.difference(univ, raw)
  end

  defp resolve_unicode_property(polarity, name, univ, opts) do
    case Unicode.property(name) do
      {:ok, set} ->
        expanded = maybe_expand_caseless(set, opts)

        case polarity do
          :positive -> IntervalSet.intersection(expanded, univ)
          :negative -> IntervalSet.difference(univ, expanded)
        end

      :error ->
        prefix = if(polarity == :positive, do: "\\p", else: "\\P")
        raise UnsupportedToken, token: "#{prefix}{#{name}}"
    end
  end

  defp string_in_universe?(str, univ) do
    str
    |> String.to_charlist()
    |> Enum.all?(&IntervalSet.member?(univ, &1))
  end
end
