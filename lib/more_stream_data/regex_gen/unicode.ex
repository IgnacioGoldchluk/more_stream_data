defmodule MoreStreamData.RegexGen.Unicode do
  @moduledoc false

  alias MoreStreamData.RegexGen.IntervalSet

  @ascii_all [{0, 127}]
  @ascii_printable [{7, 13}, {27, 27}, {32, 127}]
  @unicode_all [{0, 0xD7FF}, {0xE000, 0x10_FFFF}]
  @unicode_printable [
    {7, 13},
    {27, 27},
    {32, 127},
    {160, 0xD7FF},
    {0xE000, 0xFFFD},
    {0x10_000, 0x10_FFFF}
  ]

  @ascii_lower [{?a, ?z}]
  @ascii_upper [{?A, ?Z}]

  @chunks_key {__MODULE__, :utf8_chunks}
  @casefold_key {__MODULE__, :casefold}

  # Assigned Unicode blocks scanned with PCRE2; uniform unassigned/PUA/nonchar blocks are probed in O(1).
  @scan_ranges [
    {0x00, 0x7F, 1},
    {0x80, 0x7FF, 2},
    {0x800, 0xD7FF, 3},
    {0xE000, 0xFFFF, 3},
    {0x10_000, 0x1F_FFF, 4},
    {0x20_000, 0x2F_FFF, 4},
    {0x30_000, 0x3F_FFF, 4},
    {0xE0_000, 0xE0_FFF, 4}
  ]

  @uniform_blocks (for plane <- 0x4..0xD,
                       block <- [
                         {plane * 0x10_000, plane * 0x10_000 + 0xFFFD},
                         {plane * 0x10_000 + 0xFFFE, plane * 0x10_000 + 0xFFFF}
                       ] do
                     block
                   end) ++
                    [
                      {0xE1_000, 0xEF_FFD},
                      {0xEF_FFE, 0xEF_FFF},
                      {0xF0_000, 0xFF_FFD},
                      {0xFF_FFE, 0xFF_FFF},
                      {0x100_000, 0x10F_FFD},
                      {0x10F_FFE, 0x10F_FFF}
                    ]

  @spec ascii_all() :: IntervalSet.t()
  def ascii_all, do: @ascii_all

  @spec ascii_printable() :: IntervalSet.t()
  def ascii_printable, do: @ascii_printable

  @spec unicode_all() :: IntervalSet.t()
  def unicode_all, do: @unicode_all

  @spec unicode_printable() :: IntervalSet.t()
  def unicode_printable, do: @unicode_printable

  @spec universe(:all | :printable, boolean()) :: IntervalSet.t()
  def universe(:all, false), do: @ascii_all
  def universe(:printable, false), do: @ascii_printable
  def universe(:all, true), do: @unicode_all
  def universe(:printable, true), do: @unicode_printable

  @doc """
  Resolves a PCRE2 Unicode property name (as in `\\p{Name}`) to an `IntervalSet`.
  Results are cached in `:persistent_term`.
  """
  @spec property(String.t()) :: {:ok, IntervalSet.t()} | :error
  def property(name) when is_binary(name) do
    cache_key = {__MODULE__, :prop, name}

    case :persistent_term.get(cache_key, :miss) do
      :miss ->
        case compute_pcre_intervals("\\p{#{name}}+", [:unicode, :ucp]) do
          {:ok, set} ->
            :persistent_term.put(cache_key, set)
            {:ok, set}

          :error ->
            :error
        end

      set ->
        {:ok, set}
    end
  end

  @spec ucp_word() :: IntervalSet.t()
  def ucp_word, do: cached_pcre(:ucp_word, "\\w+", [:unicode, :ucp])

  @spec ucp_digit() :: IntervalSet.t()
  def ucp_digit, do: cached_pcre(:ucp_digit, "\\d+", [:unicode, :ucp])

  @spec ucp_space() :: IntervalSet.t()
  def ucp_space, do: cached_pcre(:ucp_space, "\\s+", [:unicode, :ucp])

  @spec unicode_blank() :: IntervalSet.t()
  def unicode_blank, do: cached_pcre(:unicode_blank, "\\h+", [:unicode])

  @spec unicode_vertical_space() :: IntervalSet.t()
  def unicode_vertical_space, do: cached_pcre(:unicode_vertical, "\\v+", [:unicode])

  @spec ucp_posix(String.t()) :: IntervalSet.t()
  def ucp_posix(name) when is_binary(name) do
    cached_pcre({:ucp_posix, name}, "[[:#{name}:]]+", [:unicode, :ucp])
  end

  @doc """
  Expands an `IntervalSet` with ASCII case-folding (`a-z` <-> `A-Z`).
  """
  @spec expand_caseless_ascii(IntervalSet.t()) :: IntervalSet.t()
  def expand_caseless_ascii(set) do
    upper_from_lower =
      set
      |> IntervalSet.intersection(@ascii_lower)
      |> Enum.map(fn {lo, hi} -> {lo - 32, hi - 32} end)

    lower_from_upper =
      set
      |> IntervalSet.intersection(@ascii_upper)
      |> Enum.map(fn {lo, hi} -> {lo + 32, hi + 32} end)

    IntervalSet.union_all([set, upper_from_lower, lower_from_upper])
  end

  @doc """
  Expands an `IntervalSet` with PCRE2 single-codepoint Unicode case-folding.
  """
  @spec expand_caseless_unicode(IntervalSet.t()) :: IntervalSet.t()
  def expand_caseless_unicode(set) do
    {fold_map, fold_entries} = casefold_data()

    extra =
      if IntervalSet.size(set) <= 128 do
        expand_small_set(set, fold_map)
      else
        expand_large_set(set, fold_entries, [])
      end

    IntervalSet.union(set, IntervalSet.from_codepoints(extra))
  end

  @doc """
  Returns all single-codepoint casefold equivalents of `cp` under Unicode `/iu` mode.
  """
  @spec casefold_equivalents(non_neg_integer()) :: [non_neg_integer()]
  def casefold_equivalents(cp) when is_integer(cp) do
    {fold_map, _entries} = casefold_data()
    Map.get(fold_map, cp, [cp])
  end

  defp expand_small_set(set, fold_map) do
    Enum.flat_map(set, fn {lo, hi} ->
      Enum.flat_map(lo..hi, &Map.get(fold_map, &1, []))
    end)
  end

  defp expand_large_set([], _entries, acc), do: List.flatten(acc)
  defp expand_large_set(_set, [], acc), do: List.flatten(acc)

  defp expand_large_set([{lo, hi} | rest_set] = set, [{cp, group} | rest_entries] = entries, acc) do
    cond do
      cp < lo -> expand_large_set(set, rest_entries, acc)
      cp > hi -> expand_large_set(rest_set, entries, acc)
      true -> expand_large_set(set, rest_entries, [group | acc])
    end
  end

  defp cached_pcre(key, pattern, opts) do
    cache_key = {__MODULE__, key}

    case :persistent_term.get(cache_key, :miss) do
      :miss ->
        {:ok, set} = compute_pcre_intervals(pattern, opts)
        :persistent_term.put(cache_key, set)
        set

      set ->
        set
    end
  end

  defp compute_pcre_intervals(pattern, opts) do
    case :re.compile(pattern, opts) do
      {:ok, mp} ->
        scanned = Enum.flat_map(utf8_chunks(), &scan_chunk(&1, mp))
        uniform = Enum.flat_map(@uniform_blocks, &probe_uniform_block(&1, mp))
        {:ok, IntervalSet.from_list(scanned ++ uniform)}

      {:error, _} ->
        :error
    end
  end

  defp scan_chunk({base, width, data}, mp) do
    case :re.run(data, mp, [:global]) do
      {:match, matches} ->
        Enum.map(matches, fn [{byte_off, byte_len}] ->
          lo = base + div(byte_off, width)
          hi = lo + div(byte_len, width) - 1
          {lo, hi}
        end)

      :nomatch ->
        []
    end
  end

  defp utf8_chunks do
    case :persistent_term.get(@chunks_key, :miss) do
      :miss ->
        chunks =
          Enum.map(@scan_ranges, fn {base, hi, width} ->
            {base, width, base..hi |> Enum.to_list() |> :unicode.characters_to_binary()}
          end)

        :persistent_term.put(@chunks_key, chunks)
        chunks

      chunks ->
        chunks
    end
  end

  defp probe_uniform_block({lo, hi}, mp) do
    case :re.run(<<lo::utf8>>, mp) do
      {:match, _} -> [{lo, hi}]
      :nomatch -> []
    end
  end

  defp casefold_data do
    case :persistent_term.get(@casefold_key, :miss) do
      :miss ->
        data = build_casefold_data()
        :persistent_term.put(@casefold_key, data)
        data

      data ->
        data
    end
  end

  defp build_casefold_data do
    pattern =
      "[\\p{Lu}\\p{Ll}\\p{Lt}\\x{00B5}\\x{0345}\\x{1FBE}\\x{2126}\\x{212A}\\x{212B}\\x{2160}-\\x{217F}\\x{24B6}-\\x{24E9}]+"

    {:ok, intervals} = compute_pcre_intervals(pattern, [:unicode, :ucp])

    by_fold =
      Enum.reduce(intervals, %{}, fn {lo, hi}, acc ->
        Enum.reduce(lo..hi, acc, &group_by_casefold/2)
      end)

    groups =
      by_fold
      |> Map.values()
      |> Enum.filter(&(length(&1) > 1))
      |> Enum.map(&Enum.sort/1)

    fold_map =
      Enum.reduce(groups, %{}, fn group, acc ->
        Enum.reduce(group, acc, &Map.put(&2, &1, group))
      end)

    fold_entries =
      fold_map
      |> Enum.sort_by(&elem(&1, 0))

    {fold_map, fold_entries}
  end

  defp group_by_casefold(cp, acc) do
    fold =
      case :unicode_util.casefold(<<cp::utf8>>) do
        [f | _] -> f
        _ -> cp
      end

    Map.update(acc, fold, [cp], &[cp | &1])
  end
end
