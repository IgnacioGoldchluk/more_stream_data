defmodule MoreStreamData.RegexGen.IntervalSetTest do
  use ExUnit.Case
  use ExUnitProperties

  alias MoreStreamData.RegexGen.IntervalSet

  describe "normalization and set operations" do
    test "from_list/1 sorts and merges overlapping and adjacent intervals" do
      assert IntervalSet.from_list([{10, 15}, {1, 5}, {6, 9}, {12, 20}, {5, 3}]) == [{1, 20}]
      assert IntervalSet.from_list([{1, 3}, {5, 7}, {4, 4}]) == [{1, 7}]
    end

    test "union/2, intersection/2, difference/2, and complement/2" do
      a = IntervalSet.from_list([{1, 5}, {10, 20}])
      b = IntervalSet.from_list([{4, 12}, {25, 30}])

      assert IntervalSet.union(a, b) == [{1, 20}, {25, 30}]
      assert IntervalSet.intersection(a, b) == [{4, 5}, {10, 12}]
      assert IntervalSet.difference(a, b) == [{1, 3}, {13, 20}]
      assert IntervalSet.complement(a, [{0, 25}]) == [{0, 0}, {6, 9}, {21, 25}]
      assert IntervalSet.size(a) == 16
      assert IntervalSet.member?(a, 15)
      refute IntervalSet.member?(a, 8)
    end

    test "minterms/1 partitions overlapping sets into minimal disjoint equivalence classes" do
      sets = [
        [{?A, ?Z}],
        [{?a, ?z}],
        [{?0, ?9}],
        [{?0, ?9}, {?A, ?Z}, {?a, ?z}],
        [{0, 127}]
      ]

      minterms = IntervalSet.minterms(sets)

      # 4 equivalence classes: digits, upper, lower, everything else in 0..127
      assert length(minterms) == 4
      assert IntervalSet.union_all(minterms) == [{0, 127}]

      # Pairwise disjoint
      for {m1, i} <- Enum.with_index(minterms),
          {m2, j} <- Enum.with_index(minterms),
          i < j do
        assert IntervalSet.intersection(m1, m2) == []
      end
    end
  end

  describe "to_stream_data/1" do
    test "raises on empty set" do
      assert_raise ArgumentError, fn -> IntervalSet.to_stream_data([]) end
    end

    test "weights ASCII positive classes proportionally by interval cardinality" do
      # [a-z0-9_]: 26 letters, 10 digits, 1 underscore (underscore should be ~1/37, not ~1/3)
      set = IntervalSet.from_list([{?a, ?z}, {?0, ?9}, {?_, ?_}])
      samples = set |> IntervalSet.to_stream_data() |> Enum.take(500)
      underscores = Enum.count(samples, &(&1 == ?_))

      assert underscores < 60
      assert Enum.all?(samples, &IntervalSet.member?(set, &1))
    end

    property "samples valid Unicode scalar values from tiered buckets without surrogates" do
      unicode_all = [{0, 0xD7FF}, {0xE000, 0x10_FFFF}]

      check all cp <- IntervalSet.to_stream_data(unicode_all) do
        assert IntervalSet.member?(unicode_all, cp)
        assert String.valid?(<<cp::utf8>>)
      end
    end
  end
end
