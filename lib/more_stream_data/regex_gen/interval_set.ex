defmodule MoreStreamData.RegexGen.IntervalSet do
  @moduledoc false

  @type interval :: {non_neg_integer(), non_neg_integer()}
  @type t :: [interval()]

  @unicode_buckets [
    {50, [{32, 126}]},
    {5, [{0, 31}, {127, 127}]},
    {25, [{0x80, 0x024F}]},
    {15, [{0x0250, 0xD7FF}, {0xE000, 0xFFFF}]},
    {5, [{0x10_000, 0x10_FFFF}]}
  ]

  @spec empty() :: t()
  def empty, do: []

  @spec empty?(t()) :: boolean()
  def empty?([]), do: true
  def empty?(_), do: false

  @spec singleton(non_neg_integer()) :: t()
  def singleton(cp) when is_integer(cp) and cp >= 0, do: [{cp, cp}]

  @spec range(non_neg_integer(), non_neg_integer()) :: t()
  def range(lo, hi) when is_integer(lo) and is_integer(hi) and lo <= hi, do: [{lo, hi}]
  def range(_lo, _hi), do: []

  @spec from_list([interval()]) :: t()
  def from_list(intervals) when is_list(intervals) do
    intervals
    |> Enum.filter(fn {lo, hi} -> lo <= hi end)
    |> Enum.sort()
    |> merge_sorted([])
  end

  @spec from_codepoints(Enumerable.t()) :: t()
  def from_codepoints(codepoints) do
    codepoints
    |> Enum.map(&{&1, &1})
    |> from_list()
  end

  @spec size(t()) :: non_neg_integer()
  def size(set) do
    Enum.reduce(set, 0, fn {lo, hi}, acc -> acc + (hi - lo + 1) end)
  end

  @spec member?(t(), non_neg_integer()) :: boolean()
  def member?([], _cp), do: false
  def member?([{lo, _hi} | _rest], cp) when cp < lo, do: false
  def member?([{lo, hi} | _rest], cp) when cp >= lo and cp <= hi, do: true
  def member?([_ | rest], cp), do: member?(rest, cp)

  @spec union(t(), t()) :: t()
  def union([], b), do: b
  def union(a, []), do: a
  def union(a, b), do: merge_two(a, b, [])

  @spec union_all([t()]) :: t()
  def union_all([]), do: []
  def union_all([single]), do: single

  def union_all(sets) do
    sets
    |> List.flatten()
    |> from_list()
  end

  @spec intersection(t(), t()) :: t()
  def intersection(a, b), do: intersect_loop(a, b, [])

  @spec difference(t(), t()) :: t()
  def difference(a, []), do: a
  def difference([], _b), do: []
  def difference(a, b), do: diff_loop(a, b, [])

  @spec complement(t(), t()) :: t()
  def complement(set, universe), do: difference(universe, set)

  @doc """
  Partitions a list of `IntervalSet`s into minimal disjoint non-empty equivalence
  classes (minterms) whose union covers the union of all input sets.
  """
  @spec minterms([t()]) :: [t()]
  def minterms(sets) when is_list(sets) do
    non_empty =
      sets
      |> Enum.reject(&empty?/1)
      |> Enum.uniq()

    case non_empty do
      [] ->
        []

      [single] ->
        [single]

      many ->
        many
        |> Enum.with_index()
        |> Enum.flat_map(fn {set, idx} ->
          bit = Bitwise.bsl(1, idx)
          Enum.flat_map(set, fn {lo, hi} -> [{lo, bit}, {hi + 1, bit}] end)
        end)
        |> Enum.sort_by(&elem(&1, 0))
        |> sweep_minterms(0, nil, %{})
    end
  end

  @doc """
  Converts a non-empty `IntervalSet` into a `StreamData` codepoint generator with
  proportional interval weighting (ASCII) or tiered Unicode sampling.
  """
  @spec to_stream_data(t()) :: StreamData.t(non_neg_integer())
  def to_stream_data([]) do
    raise ArgumentError, "character class matches no characters"
  end

  def to_stream_data([{lo, lo}]), do: StreamData.constant(lo)

  def to_stream_data(set) do
    {_lo, max_hi} = List.last(set)

    if max_hi <= 127 do
      proportional_gen(set)
    else
      tiered_unicode_gen(set)
    end
  end

  defp proportional_gen([{lo, lo}]), do: StreamData.constant(lo)
  defp proportional_gen([{lo, hi}]), do: StreamData.integer(lo..hi)

  defp proportional_gen(intervals) do
    intervals
    |> Enum.map(fn
      {lo, lo} -> {1, StreamData.constant(lo)}
      {lo, hi} -> {hi - lo + 1, StreamData.integer(lo..hi)}
    end)
    |> StreamData.frequency()
  end

  defp tiered_unicode_gen(set) do
    buckets =
      Enum.flat_map(@unicode_buckets, fn {weight, bucket} ->
        case intersection(set, bucket) do
          [] -> []
          sub -> [{weight, proportional_gen(sub)}]
        end
      end)

    case buckets do
      [{_w, gen}] -> gen
      many -> StreamData.frequency(many)
    end
  end

  defp merge_sorted([], acc), do: Enum.reverse(acc)

  defp merge_sorted([{lo, hi} | rest], [{acc_lo, acc_hi} | acc_tail]) when lo <= acc_hi + 1 do
    merge_sorted(rest, [{acc_lo, max(acc_hi, hi)} | acc_tail])
  end

  defp merge_sorted([interval | rest], acc) do
    merge_sorted(rest, [interval | acc])
  end

  defp merge_two([], b, acc), do: merge_sorted(b, acc)
  defp merge_two(a, [], acc), do: merge_sorted(a, acc)

  defp merge_two([{lo1, _} = i1 | r1] = a, [{lo2, _} = i2 | r2] = b, acc) do
    if lo1 <= lo2 do
      merge_two(r1, b, push_merged(i1, acc))
    else
      merge_two(a, r2, push_merged(i2, acc))
    end
  end

  defp push_merged({lo, hi}, [{acc_lo, acc_hi} | rest]) when lo <= acc_hi + 1 do
    [{acc_lo, max(acc_hi, hi)} | rest]
  end

  defp push_merged(interval, acc), do: [interval | acc]

  defp intersect_loop([], _b, acc), do: Enum.reverse(acc)
  defp intersect_loop(_a, [], acc), do: Enum.reverse(acc)

  defp intersect_loop([{lo1, hi1} | r1] = a, [{lo2, hi2} | r2] = b, acc) do
    lo = max(lo1, lo2)
    hi = min(hi1, hi2)
    next_acc = if(lo <= hi, do: [{lo, hi} | acc], else: acc)

    if hi1 <= hi2 do
      intersect_loop(r1, b, next_acc)
    else
      intersect_loop(a, r2, next_acc)
    end
  end

  defp diff_loop([], _b, acc), do: Enum.reverse(acc)
  defp diff_loop(a, [], acc), do: Enum.reverse(acc, a)

  defp diff_loop([{lo1, hi1} | r1] = a, [{lo2, hi2} | r2] = b, acc) do
    cond do
      hi1 < lo2 ->
        diff_loop(r1, b, [{lo1, hi1} | acc])

      hi2 < lo1 ->
        diff_loop(a, r2, acc)

      true ->
        acc = if(lo1 < lo2, do: [{lo1, lo2 - 1} | acc], else: acc)

        if hi1 > hi2 do
          diff_loop([{hi2 + 1, hi1} | r1], r2, acc)
        else
          diff_loop(r1, b, acc)
        end
    end
  end

  defp sweep_minterms([], _sig, _prev_pos, groups) do
    groups
    |> Map.values()
    |> Enum.map(fn intervals -> intervals |> Enum.reverse() |> merge_sorted([]) end)
    |> Enum.sort()
  end

  defp sweep_minterms([{pos, _bit} | _] = events, sig, prev_pos, groups) do
    groups =
      if sig != 0 and prev_pos != nil and prev_pos < pos do
        Map.update(groups, sig, [{prev_pos, pos - 1}], &[{prev_pos, pos - 1} | &1])
      else
        groups
      end

    {next_sig, rest} = consume_events_at(events, pos, sig)
    sweep_minterms(rest, next_sig, pos, groups)
  end

  defp consume_events_at([{pos, bit} | rest], pos, sig) do
    consume_events_at(rest, pos, Bitwise.bxor(sig, bit))
  end

  defp consume_events_at(rest, _pos, sig), do: {sig, rest}
end
