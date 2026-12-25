defmodule MoreStreamData.RegexGen.StrategyTest do
  use ExUnit.Case
  use ExUnitProperties

  import ExUnit.CaptureIO

  alias MoreStreamData.RegexGen.Strategy

  describe "options validation" do
    test "raises on invalid character_set" do
      assert_raise ArgumentError, ~r/character_set/, fn ->
        Strategy.from_regex(~r/./, character_set: :invalid)
      end
    end
  end

  describe "max_length option" do
    test "raises if max_length is not a positive number" do
      pattern = ~r/\d+/

      for invalid <- [0, 1.5, -5, "-2"] do
        assert_raise ArgumentError, ~r/max_length must be a positive integer, .*/, fn ->
          Strategy.from_regex(pattern, max_length: invalid)
        end
      end
    end

    test "raises if max_length is impossible" do
      assert_raise ArgumentError, ~r/max_length=3 .*/, fn ->
        Strategy.from_regex(~r/\w{5,10}/, max_length: 3)
      end

      assert_raise ArgumentError, ~r/max_length=3 .*/, fn ->
        Strategy.from_regex(~r/^b{10}$/, max_length: 3)
      end

      assert_raise ArgumentError, ~r/max_length=3 .*/, fn ->
        Strategy.from_regex(~r/^a{2}b{2}$/, max_length: 3)
      end

      assert_raise ArgumentError, ~r/max_length=10 .*/, fn ->
        Strategy.from_regex(~r/^(abc){5}$/, max_length: 10)
      end
    end

    test "prunes infeasible union branches when max_length allows another branch" do
      samples = Strategy.from_regex(~r/^(a|b{10,12})$/, max_length: 3) |> Enum.take(10)
      assert Enum.all?(samples, &(&1 == "a"))
    end

    property "propagates length budget across multiple quantifiers and variable groups" do
      pattern1 = ~r/^\w+-\w+-\w+$/
      pattern2 = ~r/^(a+b){1,4}$/

      check all s1 <- Strategy.from_regex(pattern1, max_length: 8),
                s2 <- Strategy.from_regex(pattern2, max_length: 8) do
        assert String.length(s1) <= 8
        assert Regex.match?(pattern1, s1)
        assert String.length(s2) <= 8
        assert Regex.match?(pattern2, s2)
      end
    end

    property "respects max_length with multiline and unanchored patterns" do
      for pattern <- [~r/^abc$/m, ~r/^abc/m, ~r/abc$/m, ~r/abc/] do
        check all str <- Strategy.from_regex(pattern, max_length: 6, character_set: :printable) do
          assert String.length(str) <= 6
          assert Regex.match?(pattern, str)
        end
      end
    end

    test "handles zero-minimum quantifiers with q_min > max_length without reversed range warning" do
      pattern = ~r/^(a?){5}$/

      stderr =
        capture_io(:stderr, fn ->
          for str <- Enum.take(Strategy.from_regex(pattern, max_length: 3), 10) do
            assert String.length(str) <= 3
            assert Regex.match?(pattern, str)
          end
        end)

      assert stderr == ""
    end
  end

  describe "character class and escape regressions" do
    test "leading ']', POSIX classes, octal escapes, \\Q...\\E, and lookaround-only groups generate matching strings" do
      patterns = [
        ~r/^[]a]$/,
        ~r/^[^]a]$/,
        ~r/^[[:alpha:]]+$/,
        ~r/^[[:^digit:]]$/,
        ~r/^\012$/,
        ~r/^\Qa.b[1]+\E$/,
        ~r/a((?!b))c/,
        ~r/((?!a)|b)/
      ]

      for pattern <- patterns do
        for str <- Enum.take(Strategy.from_regex(pattern, character_set: :printable), 10) do
          assert Regex.match?(pattern, str)
        end
      end
    end

    test "empty negated POSIX siblings, \\Q...\\E class edges, [\\b], octal escapes, and group scanners match PCRE" do
      patterns = [
        ~r/^[[:^ascii:]a]$/,
        ~r/^[[:^ascii:][:digit:]]$/,
        ~r/^[\Qa\E-z]$/,
        ~r/^[a-\Qz\E]$/,
        ~r/^[\Qab\E-z]$/,
        ~r/^[a-\Qxy\E]$/,
        ~r/^[\Qa-\Ez]$/,
        ~r/^[a\Q-z\E]$/,
        ~r/^[a-\Q\Ez]$/,
        ~r/^[\Q\E]]$/,
        ~r/^[^\Q\E]a]$/,
        ~r/^[\E]a]$/,
        ~r/^[a\Eb]$/,
        ~r/^a\Eb$/,
        ~r/^[\b]$/,
        ~r/^\100$/,
        ~r/^[\101]$/,
        ~r/^(a)\10$/,
        ~r/(?![]a)b])c/,
        ~r/(?![[:alpha:])])1/,
        ~r/(?!a\Q)\Eb)c/,
        ~r/(?>[]a|b])/,
        ~r/(?>[^]a|b])/,
        ~r/(?>[[:alpha:]|])/,
        ~r/(?>a\Q|\Eb)/
      ]

      for pattern <- patterns do
        for str <- Enum.take(Strategy.from_regex(pattern, character_set: :printable), 15) do
          assert Regex.match?(pattern, str),
                 "Expected #{inspect(str)} to match #{inspect(pattern)}"
        end
      end

      assert_raise ArgumentError, "negative character class matches no characters", fn ->
        Strategy.from_regex(~r/^[[:^ascii:]]$/, [])
      end
    end
  end

  describe "special characters" do
    test "escaped '/' is treated as literal character" do
      pattern = ~r/^http:\/\/www\.[a-z]+\.com$/

      pattern
      |> Strategy.from_regex([])
      |> Enum.take(10)
      |> Enum.each(fn str -> assert Regex.match?(pattern, str) end)
    end
  end

  property "single character regex" do
    pattern = ~r/[a-zA-Z0-9_-]/

    check all regex <- Strategy.from_regex(pattern, []) do
      assert Regex.match?(pattern, regex)
    end
  end

  property "generates the same string when regex pattern with literals is provided" do
    check all regex <- StreamData.string(:alphanumeric, min_length: 1),
              str <- Strategy.from_regex(regex, []) do
      assert Regex.match?(Regex.compile!(regex), str)
    end
  end

  property "generates one of the options when union is provided" do
    check all opt1 <- StreamData.string(:alphanumeric, min_length: 1),
              opt2 <- StreamData.string(:alphanumeric, min_length: 2),
              opt3 <- StreamData.string(:alphanumeric, min_length: 3),
              str <- Strategy.from_regex("^(#{opt1}|#{opt2}|#{opt3})$", []) do
      assert Enum.any?([opt1, opt2, opt3], fn opt -> opt == str end)
    end
  end

  property "range with exact length generates strings of the specified length" do
    check all len <- StreamData.positive_integer(),
              str <- Strategy.from_regex("^\\d{#{len}}$", []) do
      assert String.length(str) == len
      assert String.to_integer(str) |> is_number()
    end
  end

  property "range with unspecified max length generates strings of at least min length" do
    check all min_length <- StreamData.positive_integer(),
              str <- Strategy.from_regex("\\w{#{min_length},}", []) do
      assert String.length(str) >= min_length
    end
  end

  describe "special quantifiers" do
    property "'+' generates regex of length >= 1" do
      check all str <- Strategy.from_regex("^\\W+$", []) do
        assert String.length(str) >= 1
      end
    end

    property "'?' generates regex of length <= 1" do
      check all str <- Strategy.from_regex("^\\s?$", []) do
        assert String.length(str) <= 1
      end
    end
  end

  property "'.' generates anything except for '\\n' in default LF mode" do
    pattern = ~r/^.+$/

    check all str <- Strategy.from_regex(pattern, character_set: :printable) do
      assert Regex.match?(pattern, str)

      str
      |> String.graphemes()
      |> Enum.each(fn c -> refute c == "\n" end)
    end
  end

  test "'.' in default LF mode can generate '\\r' and matches PCRE" do
    pattern = ~r/^.{200}$/
    samples = Strategy.from_regex(pattern, character_set: :printable) |> Enum.take(20)

    assert Enum.all?(samples, &Regex.match?(pattern, &1))
    assert Enum.any?(samples, &String.contains?(&1, "\r"))
  end

  describe "character class" do
    property "generates from literals" do
      check all literals <- StreamData.string(:alphanumeric, min_length: 1),
                str <- Strategy.from_regex("^[#{literals}]+$", []) do
        codepoints = String.codepoints(literals)

        assert String.length(str) >= 1

        str
        |> String.codepoints()
        |> Enum.each(fn codepoint -> assert codepoint in codepoints end)
      end
    end

    property "negative character class rejects elements" do
      check all str <- Strategy.from_regex("^[^a-zA-Z]$", []) do
        str
        |> to_charlist()
        |> Enum.each(fn char ->
          refute Enum.member?(?a..?z, char) or Enum.member?(?A..?Z, char)
        end)
      end
    end

    test "negative '\D' generates digits" do
      [str] = Strategy.from_regex(~r/^[^\D]{100}$/, []) |> Enum.take(1)
      assert String.length(str) == 100

      digits = Enum.to_list(?0..?9)

      str
      |> to_charlist()
      |> Enum.each(fn char -> assert Enum.member?(digits, char) end)
    end

    test "negative '\d' generates everything except digits" do
      [str] = Strategy.from_regex(~r/^[^\d]{100}$/, []) |> Enum.take(1)
      assert String.length(str) == 100

      digits = Enum.to_list(?0..?9)

      str
      |> to_charlist()
      |> Enum.each(fn char -> refute Enum.member?(digits, char) end)
    end

    test "negative literals" do
      [str] = Strategy.from_regex(~r/^[^abcdefghijklmnopqrstuvwxyz]{100}$/, []) |> Enum.take(1)
      assert String.length(str) == 100
      invalid_range = Enum.to_list(?a..?z)

      str
      |> to_charlist()
      |> Enum.each(fn char -> refute Enum.member?(invalid_range, char) end)
    end

    test "negative spaces and blank does not contains spaces" do
      [str] = Strategy.from_regex(~r/^[^\s\h]{100}$/, []) |> Enum.take(1)
      assert String.length(str) == 100

      spaces = [?\r, ?\n, ?\t, ?\f, ?\v, 32]

      str
      |> to_charlist()
      |> Enum.each(fn char -> refute Enum.member?(spaces, char) end)
    end

    test "negative non spaces and non blank only generates spaces and blank" do
      [str] = Strategy.from_regex(~r/^[^\S\H]{100}$/, []) |> Enum.take(1)

      assert String.length(str) == 100
      spaces = [?\r, ?\n, ?\t, ?\f, ?\v, 32]

      str
      |> to_charlist()
      |> Enum.each(fn char -> assert Enum.member?(spaces, char) end)
    end

    test "negative word generates non word" do
      [str] = Strategy.from_regex(~r/^[^\w]{100}$/, []) |> Enum.take(1)

      words =
        Enum.concat([Enum.to_list(?a..?z), Enum.to_list(?A..?Z), Enum.to_list(?0..?9), [?_]])

      str
      |> to_charlist()
      |> Enum.each(fn char -> refute Enum.member?(words, char) end)
    end

    test "negative non word generates  word" do
      [str] = Strategy.from_regex(~r/^[^\W]{100}$/, []) |> Enum.take(1)

      words =
        Enum.concat([Enum.to_list(?a..?z), Enum.to_list(?A..?Z), Enum.to_list(?0..?9), [?_]])

      str
      |> to_charlist()
      |> Enum.each(fn char -> assert Enum.member?(words, char) end)
    end

    test "negative vertical space and non-vertical space work properly" do
      verticals = [?\n, ?\v, ?\r, ?\f]

      [non_v] = Strategy.from_regex(~r/^[^\v]{50}$/, []) |> Enum.take(1)

      non_v
      |> to_charlist()
      |> Enum.each(fn char -> refute Enum.member?(verticals, char) end)

      [only_v] = Strategy.from_regex(~r/^[^\V]{50}$/, []) |> Enum.take(1)

      only_v
      |> to_charlist()
      |> Enum.each(fn char -> assert Enum.member?(verticals, char) end)
    end

    test "negative class matching only control/vertical characters does not crash" do
      pattern = ~r/^[^\S\h]$/

      for str <- Enum.take(Strategy.from_regex(pattern, []), 20) do
        assert Regex.match?(pattern, str)
      end
    end

    test "empty negative character class raises ArgumentError" do
      assert_raise ArgumentError, "negative character class matches no characters", fn ->
        Strategy.from_regex(~r/^[^\s\S]$/, [])
      end
    end

    property "negative character class respects caseless (/i) modifier" do
      pattern = ~r/^[^a-z]$/i

      check all str <- Strategy.from_regex(pattern, []) do
        assert Regex.match?(pattern, str)
      end
    end

    property "nested negated POSIX class respects caseless (/i) modifier" do
      pattern = ~r/^[^[:^lower:]]$/i

      check all str <- Strategy.from_regex(pattern, []) do
        assert Regex.match?(pattern, str)
      end
    end
  end

  describe "caseless (/i) generation" do
    test "does not corrupt non-ASCII literals like ß, µ, or é" do
      for pattern <- [~r/^ß$/i, ~r/^µ$/i, ~r/^é$/i] do
        for str <- Enum.take(Strategy.from_regex(pattern, []), 20) do
          assert Regex.match?(pattern, str)
          assert String.length(str) == 1
        end
      end
    end

    test "expands ASCII literals, ranges, and POSIX classes case-insensitively" do
      for pattern <- [~r/^abc123$/i, ~r/^[a-c]$/i, ~r/^[Z-a]$/i, ~r/^[A-d]$/i, ~r/^[[:lower:]]$/i] do
        samples = Strategy.from_regex(pattern, []) |> Enum.take(50)
        assert Enum.all?(samples, &Regex.match?(pattern, &1))
        assert Enum.any?(samples, &(&1 != String.downcase(&1)))
        assert Enum.any?(samples, &(&1 != String.upcase(&1)))
      end
    end
  end

  describe "meta sequences" do
    test ":vertical_space and :non_vertical_space generate from line breaks" do
      samples = Strategy.from_regex("^\v\V$", []) |> Enum.take(10)

      verticals = [?\n, ?\v, ?\r, ?\f]

      samples
      |> Enum.map(&to_charlist/1)
      |> Enum.each(fn [vertical, non_vertical] ->
        assert Enum.member?(verticals, vertical)
        refute Enum.member?(verticals, non_vertical)
      end)
    end

    test "blank only generates horizontal whitespace (space and tab)" do
      samples = Strategy.from_regex("^\\h{1,20}$", []) |> Enum.take(20)

      Enum.each(samples, fn str ->
        assert Regex.match?(~r/^\h{1,20}$/, str)
      end)
    end

    property ":non_blank excludes both space and tab" do
      pattern = ~r/^\H+$/

      check all str <- Strategy.from_regex(pattern, character_set: :printable) do
        assert Regex.match?(pattern, str)
      end
    end

    test "control escape \\cM generates carriage return" do
      [str] = Strategy.from_regex(~r/^\cM$/, []) |> Enum.take(1)
      assert str == "\r"
      assert Regex.match?(~r/^\cM$/, str)
    end

    property ":non_digit does not generate digits" do
      check all str <- Strategy.from_regex("^\\D*$", character_set: :printable) do
        str
        |> String.graphemes()
        |> Enum.each(fn codepoint ->
          refute Enum.member?(String.graphemes("0123456789"), codepoint)
        end)
      end
    end

    property ":non_space does not generate spaces" do
      check all str <- Strategy.from_regex("^\\S*$", character_set: :printable) do
        str
        |> String.graphemes()
        |> Enum.each(fn codepoint ->
          refute Enum.member?(["\r", "\n", "\t", "\f", "\v", " "], codepoint)
        end)
      end
    end
  end

  property "concatenates special characters" do
    check all str <- Strategy.from_regex("^\\d[a-z]$", character_set: :printable) do
      [c1, c2] = to_charlist(str)
      assert c1 in ?0..?9
      assert c2 in ?a..?z
    end
  end

  property "only includes printable characters when character_set: :printable" do
    check all str <- Strategy.from_regex(~r/.{200}/, character_set: :printable) do
      assert String.printable?(str)
    end
  end

  describe "anchors" do
    property "$ and ^ are allowed multiple times in unions" do
      regex = ~r/^asd$|^def$/

      check all str <- Strategy.from_regex(regex, []) do
        assert Regex.match?(regex, str)
      end
    end

    property "can generate additional text after regex if '$' is not specified" do
      check all str <- Strategy.from_regex(~r/^asd/, []) do
        assert String.starts_with?(str, "asd")
        assert String.length(str) >= 3
      end
    end

    property "can generate additional text before regex if '^' is not specified" do
      check all str <- Strategy.from_regex(~r/asd$/, []) do
        assert String.ends_with?(str, "asd")
        assert String.length(str) >= 3
      end
    end
  end

  describe "remove_extended/1" do
    test "preserves '#' and newline inside character classes" do
      assert Strategy.remove_extended("^[#]$") == "^[#]$"
      assert Strategy.remove_extended("^[a\nb]$") == "^[a\nb]$"
    end

    test "preserves escaped whitespace, escaped backslash before comment, and escaped ']' in class" do
      assert Strategy.remove_extended("^\\ a$") == "^ a$"
      assert Strategy.remove_extended("^\\\\# comment\n$") == "^\\\\$"
      assert Strategy.remove_extended("^[a\\]#]$") == "^[a\\]#]$"
      assert Strategy.remove_extended("(?# [ # ) a") == "(?# [ # )a"
    end

    test "preserves POSIX classes and \\Q...\\E quoted literals in extended mode" do
      assert Strategy.remove_extended("^[[:alpha:] #]$") == "^[[:alpha:] #]$"
      assert Strategy.remove_extended("^\\Q a # b \\E$") == "^\\Q a # b \\E$"
      assert Strategy.remove_extended("^[\\Q\\E] #]$") == "^[\\Q\\E] #]$"
      assert Strategy.remove_extended("^[\\E] #]$") == "^[\\E] #]$"

      for pattern <- [
            ~r/^[[:alpha:] #]$/x,
            ~r/^\Q a # b \E$/x,
            ~r/^[\Q\E] #]$/x,
            ~r/^[\E] #]$/x,
            ~r/^[^\Q\E] #]$/x
          ] do
        for str <- Enum.take(Strategy.from_regex(pattern, []), 10) do
          assert Regex.match?(pattern, str)
        end
      end
    end
  end
end
