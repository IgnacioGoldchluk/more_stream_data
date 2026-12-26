defmodule MoreStreamData.RegexGen.StrategyTest do
  use ExUnit.Case
  use ExUnitProperties

  import ExUnit.CaptureIO

  alias MoreStreamData.Exceptions.UnsupportedToken
  alias MoreStreamData.RegexGen.{CharClass, IntervalSet, Strategy, Unicode}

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
      chars = to_charlist(str)
      assert length(chars) == 100

      digits = Enum.to_list(?0..?9)
      Enum.each(chars, fn char -> assert Enum.member?(digits, char) end)
    end

    test "negative '\d' generates everything except digits" do
      [str] = Strategy.from_regex(~r/^[^\d]{100}$/, []) |> Enum.take(1)
      chars = to_charlist(str)
      assert length(chars) == 100

      digits = Enum.to_list(?0..?9)
      Enum.each(chars, fn char -> refute Enum.member?(digits, char) end)
    end

    test "negative literals" do
      [str] = Strategy.from_regex(~r/^[^abcdefghijklmnopqrstuvwxyz]{100}$/, []) |> Enum.take(1)
      chars = to_charlist(str)
      assert length(chars) == 100

      invalid_range = Enum.to_list(?a..?z)
      Enum.each(chars, fn char -> refute Enum.member?(invalid_range, char) end)
    end

    test "negative spaces and blank does not contains spaces" do
      [str] = Strategy.from_regex(~r/^[^\s\h]{100}$/, []) |> Enum.take(1)
      chars = to_charlist(str)
      assert length(chars) == 100

      spaces = [?\r, ?\n, ?\t, ?\f, ?\v, 32]
      Enum.each(chars, fn char -> refute Enum.member?(spaces, char) end)
    end

    test "negative non spaces and non blank only generates spaces and blank" do
      [str] = Strategy.from_regex(~r/^[^\S\H]{100}$/, []) |> Enum.take(1)
      chars = to_charlist(str)
      assert length(chars) == 100

      spaces = [?\r, ?\n, ?\t, ?\f, ?\v, 32]
      Enum.each(chars, fn char -> assert Enum.member?(spaces, char) end)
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

  describe "fullmatch? and alphabet options" do
    test "validates fullmatch? and alphabet options" do
      assert_raise ArgumentError, ~r/fullmatch\? must be a boolean/, fn ->
        Strategy.from_regex(~r/abc/, fullmatch?: :yes)
      end

      assert_raise ArgumentError, ~r/alphabet/, fn ->
        Strategy.from_regex(~r/abc/, alphabet: "")
      end

      assert_raise ArgumentError, ~r/alphabet/, fn ->
        Strategy.from_regex(~r/abc/, alphabet: [])
      end

      assert_raise ArgumentError, ~r/alphabet/, fn ->
        Strategy.from_regex(~r/abc/, alphabet: 123)
      end

      assert_raise ArgumentError, ~r/alphabet contains no valid characters/, fn ->
        Strategy.from_regex(~r/./, alphabet: "é")
      end
    end

    property "fullmatch?: true matches entire string without surrounding noise" do
      pattern = ~r/[A-Z]{3}-\d{4}/
      anchored = ~r/\A[A-Z]{3}-\d{4}\z/

      check all str <- Strategy.from_regex(pattern, fullmatch?: true) do
        assert Regex.match?(anchored, str)
        assert String.length(str) == 8
      end
    end

    property "fullmatch?: true overrides multiline and \\Z trailing newlines" do
      check all s1 <- Strategy.from_regex(~r/^abc$/m, fullmatch?: true),
                s2 <- Strategy.from_regex(~r/abc\Z/, fullmatch?: true) do
        assert s1 == "abc"
        assert s2 == "abc"
      end
    end

    property "alphabet constrains generated characters across classes, dots, and padding" do
      check all s1 <- Strategy.from_regex(~r/^[a-z0-9]+$/, alphabet: "ab12"),
                s2 <- Strategy.from_regex(~r/^.+$/, alphabet: ?x..?z),
                s3 <- Strategy.from_regex(~r/ab/, alphabet: MapSet.new(["a", "b", "c"])),
                s4 <- Strategy.from_regex(~r/^\p{L}+$/u, alphabet: ["a", "é", "Ω"]) do
        assert Regex.match?(~r/^[ab12]+$/, s1)
        assert Regex.match?(~r/^[xyz]+$/, s2)
        assert Regex.match?(~r/^[abc]*ab[abc]*$/, s3)
        assert Regex.match?(~r/^[aéΩ]+$/u, s4)
      end
    end
  end

  describe "non-/u single-byte UTF-8 soundness" do
    property "default character_set: :all generates valid matching strings for '.', \\D, \\S, \\H, \\V, \\W" do
      for pattern <- [~r/^.$/, ~r/^\D$/, ~r/^\S$/, ~r/^\H$/, ~r/^\V$/, ~r/^\W$/] do
        check all str <- Strategy.from_regex(pattern, []) do
          assert Regex.match?(pattern, str)
          assert byte_size(str) == 1
        end
      end
    end
  end

  describe "Unicode mode (/u, :ucp, \\p{...}, /iu)" do
    property "supports /u, (*UTF)(*UCP), \\p{...}/\\P{...}, POSIX under :ucp, and /iu case folding" do
      patterns = [
        ~r/^.+$/u,
        ~r/^\w+$/u,
        ~r/^\d+$/u,
        ~r/^\s+$/u,
        ~r/^\h+$/u,
        ~r/^\v+$/u,
        ~r/^\p{L}+$/u,
        ~r/^\p{Nd}+$/u,
        ~r/^\p{Greek}+$/u,
        ~r/^\pL+$/u,
        ~r/^\P{ASCII}+$/u,
        ~r/^[\p{Lu}\d]+$/u,
        ~r/^[[:alpha:]]+$/u,
        ~r/^[^a-z]$/iu,
        ~r/(*UTF)(*UCP)^\w+$/
      ]

      for pattern <- patterns do
        check all str <- Strategy.from_regex(pattern, []) do
          assert String.valid?(str)
          assert Regex.match?(pattern, str)
        end
      end
    end

    test "Unicode /iu expands non-ASCII casefold equivalents accurately" do
      for {pattern, expected_variants} <- [
            {~r/^é$/iu, ["é", "É"]},
            {~r/^ß$/iu, ["ß", "ẞ"]},
            {~r/^k$/iu, ["k", "K", "\u212A"]},
            {~r/^s$/iu, ["s", "S", "\u017F"]}
          ] do
        samples = Strategy.from_regex(pattern, []) |> Enum.take(40)
        assert Enum.all?(samples, &Regex.match?(pattern, &1))
        assert Enum.any?(samples, &(&1 in expected_variants))
      end
    end

    test ":unicode without :ucp keeps \\d ASCII while allowing Unicode '.'" do
      digits_re = Regex.compile!("^\\d+$", [:unicode])

      for str <- Enum.take(Strategy.from_regex(digits_re, []), 25) do
        assert Regex.match?(digits_re, str)
        assert Regex.match?(~r/^[0-9]+$/, str)
      end
    end

    test "unknown Unicode property raises UnsupportedToken" do
      assert_raise UnsupportedToken, ~r/unknown Unicode property/, fn ->
        CharClass.resolve(
          {:unicode_property, :positive, "NotARealProp"},
          character_set: :all,
          regex_opts: [:unicode]
        )
      end
    end
  end

  describe "newline modes, \\Z, and \\R" do
    property "handles (*LF), (*CR), (*CRLF), (*ANYCRLF), (*ANY), (*NUL), :newline opts, \\Z, and \\R" do
      patterns = [
        ~r/^a\Z/,
        ~r/(*LF)^.+$/m,
        ~r/(*CR)^.+$/m,
        ~r/(*CRLF)^.+$/m,
        ~r/(*ANYCRLF)^.+$/m,
        ~r/(*ANY)^.+$/m,
        ~r/(*NUL)^.+$/m,
        ~r/(*CRLF)^a\Z/,
        ~r/(*CR)^a\Z/,
        ~r/(*NUL)^a\Z/,
        ~r/^\R$/,
        ~r/(*BSR_ANYCRLF)^\R$/,
        ~r/^\R$/u,
        Regex.compile!("^a.+b$", [{:newline, :anycrlf}, :multiline])
      ]

      for pattern <- patterns do
        check all str <- Strategy.from_regex(pattern, []) do
          assert Regex.match?(pattern, str)
        end
      end
    end
  end

  describe "inline flags and mid-pattern anchors" do
    property "supports standalone and scoped inline flags (?i), (?m), (?s), (?x), (?^...), and (?|...)" do
      patterns = [
        ~r/^(?i)abc$/,
        ~r/^a(?i)b|c$/,
        ~r/^(?i)a(?-i)b|c$/,
        ~r/^(a(?i)b)c$/,
        ~r/^(?i:abc)def$/,
        ~r/^(?-i:abc)def$/i,
        ~r/^(?s:.)$/,
        ~r/^(?-s:.)$/s,
        ~r/(?m)^abc$/,
        ~r/(?-m)^abc$/m,
        ~r/(?x) a b # comment\n c/,
        ~r/^(?-x:a b) c$/x,
        ~r/^(?^:abc)$/i,
        ~r/^(?|(a)|(b))$/
      ]

      for pattern <- patterns do
        check all str <- Strategy.from_regex(pattern, []) do
          assert Regex.match?(pattern, str)
        end
      end
    end

    property "supports mid-pattern anchors in multiline mode" do
      for pattern <- [~r/a\n^b/m, ~r/a$\nb/m, ~r/^a\n^b$/m, ~r/(*CRLF)a\r\n^b/m, ~r/(?m)a\n^b/] do
        check all str <- Strategy.from_regex(pattern, []) do
          assert Regex.match?(pattern, str)
        end
      end
    end

    test "raises ArgumentError for statically unsatisfiable mid-pattern anchors" do
      for pattern <- [~r/a^b/, ~r/a$b/, ~r/a\Ab/, ~r/a\zb/] do
        assert_raise ArgumentError, ~r/cannot match any string/, fn ->
          Strategy.from_regex(pattern, [])
        end
      end
    end
  end

  describe "word boundaries (\\b and \\B)" do
    property "generates matching strings for leading, trailing, internal, and Unicode boundaries" do
      patterns = [
        ~r/\bword\b/,
        ~r/\b\d{4}\b/,
        ~r/^\b\w+\b$/,
        ~r/\w+\b\W+/,
        ~r/^\w+\b\s+\b\w+$/,
        ~r/\Bfoo\B/,
        ~r/^\w\B\w$/,
        ~r/^(?:a|!)\b\w$/,
        ~r/^a?\bb?$/,
        ~r/\b!$/,
        ~r/^\b\w+\b$/u
      ]

      for pattern <- patterns do
        check all str <- Strategy.from_regex(pattern, []) do
          assert Regex.match?(pattern, str)
        end
      end
    end

    test "raises ArgumentError for statically unsatisfiable word boundaries" do
      for pattern <- [~r/^\b$/, ~r/^\w\b\w$/, ~r/^\b!$/] do
        assert_raise ArgumentError, ~r/cannot match any string/, fn ->
          Strategy.from_regex(pattern, [])
        end
      end
    end
  end

  describe "capture-group backreferences" do
    property "generates matching strings for numeric, named, relative, caseless, and branch-reset backrefs" do
      patterns = [
        ~r/^(\w+)-\1$/,
        ~r/^(?<tag>[a-z]+)>\k<tag>$/,
        ~r/^(?P<x>\d+):(?P=x)$/,
        ~r/^(?'q'['"])[a-z]+\k'q'$/,
        ~r/^(\d+)\g{1}$/,
        ~r/^(\d+)(\w+)\g{-1}\g{-2}$/,
        ~r/^([a-z])\1$/i,
        ~r/^(a)?\1$/,
        ~r/^(?|(\d+)|([a-z]+))-\1$/
      ]

      for pattern <- patterns do
        check all str <- Strategy.from_regex(pattern, []) do
          assert Regex.match?(pattern, str)
        end
      end
    end
  end

  describe "positive lookahead and positive lookbehind" do
    property "generates matching strings constructively for chained password-validator lookaheads" do
      pattern = ~r/^(?=.*[A-Z])(?=.*[a-z])(?=.*\d)(?=.*[!@#$%^&*])[A-Za-z\d!@#$%^&*]{8,16}$/

      check all str <- Strategy.from_regex(pattern, max_length: 12) do
        assert String.length(str) in 8..12
        assert Regex.match?(pattern, str)
      end
    end

    property "supports trailing/internal lookahead, leading/internal lookbehind, and combined patterns" do
      patterns = [
        ~r/foo(?=bar)/,
        ~r/foo(?=bar)b/,
        ~r/foo(?=b)bar/,
        ~r/foo(?=bar$)/,
        ~r/^(?=a$)a$/,
        ~r/^(?=.*\bfoo\b)[a-z ]{5,10}$/,
        ~r/^(?i:(?=a)[A-Z])$/,
        ~r/(?<=\$)\d+/,
        ~r/(?<=foo|bar)\d+/,
        ~r/(?<=^foo)\d+/,
        ~r/^\w+(?<=ing)$/,
        ~r/^[a-z]{4,8}(?<=ed|ing)$/,
        ~r/b(?<=ab)c/,
        ~r/(?<=@)[a-z]+(?=\.com)/,
        ~r/^(?=.*[A-Z])(?=.*\d)[A-Za-z\d]{6,10}(?<=!|\d)$/
      ]

      for pattern <- patterns do
        check all str <- Strategy.from_regex(pattern, []) do
          assert Regex.match?(pattern, str)
        end
      end
    end

    test "raises ArgumentError for statically unsatisfiable lookarounds" do
      for pattern <- [
            ~r/^foo(?=bar)$/,
            ~r/^(?=a)b$/,
            ~r/^(?=a$)ab$/,
            ~r/foo(?=bar)baz/,
            ~r/^a(?<=b)$/,
            ~r/(?=ab)a\Z/,
            ~r/a(?=b)\Z/,
            ~r/a\b(?=b)b/,
            ~r/ax(?=b)^b/m,
            ~r/(?:(?=a)a)^b/m,
            ~r/$(?=a)a/,
            ~r/a(?<=a)^/,
            ~r/foo(?=^bar)bar/,
            ~r/foo(?<=foo$)bar/,
            ~r/(*CRLF)a\n^b/m,
            ~r/(*CRLF)a\r^b/m,
            ~r/(*CRLF)a$\nb/m
          ] do
        assert_raise ArgumentError, ~r/cannot match any string/, fn ->
          Strategy.from_regex(pattern, [])
        end
      end
    end
  end

  describe "soundness & regression edge cases" do
    property "automaton edge-locking preserves nested anchors, boundaries, and \\Z in unanchored patterns" do
      patterns = [
        ~r/a\b|b/,
        ~r/(?i:a\b)/,
        ~r/(?=a\b)a/,
        ~r/(?=a$)a/,
        ~r/(?=a\z)a/,
        ~r/a(?<=^a)/,
        ~r/(?:^a|b)(?=c)/,
        ~r/foo(?=bar$)|baz/,
        ~r/(*CRLF)a\Z|b(?=c)/,
        ~r/(*ANY)a\Z|b(?=c)/,
        ~r/(*CRLF)(?=a)a\Z/,
        ~r/a\B(?=b)b/,
        ~r/(?:(?=a)a)\Bb/
      ]

      for pattern <- patterns do
        check all str <- Strategy.from_regex(pattern, []) do
          assert Regex.match?(pattern, str)
        end
      end
    end

    property "nullable word-boundary patterns never generate boundary-less matches" do
      for pattern <- [~r/\ba?/, ~r/a?\b/, ~r/\b\w*/, ~r/\ba?\b/, ~r/\Ba?/] do
        check all str <- Strategy.from_regex(pattern, []) do
          assert Regex.match?(pattern, str)
        end
      end
    end

    test "word boundaries and backreferences validate minimum length against :max_length upfront" do
      for {pattern, max_len} <- [
            {~r/\b!\b/, 2},
            {~r/\Bword\B/, 5},
            {~r/\b!/, 1},
            {~r/\Ba/, 1},
            {~r/^([a-z]{3})-\1$/, 5}
          ] do
        assert_raise ArgumentError, ~r/max_length=#{max_len}/, fn ->
          Strategy.from_regex(pattern, max_length: max_len)
        end
      end
    end

    test "fallback path strips internal anchors and boundaries cleanly without crashing" do
      patterns = [
        ~r/a\n^(\w+)\1/m,
        ~r/^(\w+)\b\s+\b\1$/,
        ~r/(\w+)\B\1/,
        ~r/a{201}\b /,
        ~r/a{201}\n^b/m
      ]

      for pattern <- patterns do
        for str <- Enum.take(Strategy.from_regex(pattern, []), 10) do
          assert Regex.match?(pattern, str)
        end
      end
    end

    property "negative lookarounds with captures preserve backreference numbering" do
      for pattern <- [~r/(?!(?<x>a))(?<y>b)\k<y>/, ~r/(?!(a))(b)\2/] do
        check all str <- Strategy.from_regex(pattern, []) do
          assert Regex.match?(pattern, str)
        end
      end
    end

    test "caseless literals respect :alphabet, non-/u high byte escapes raise, and empty positive class message is accurate" do
      for str <- Enum.take(Strategy.from_regex(~r/^a$/i, alphabet: "A"), 20) do
        assert str == "A"
      end

      for str <- Enum.take(Strategy.from_regex(~r/^k$/iu, alphabet: "kK"), 20) do
        assert str in ["k", "K"]
      end

      for pattern <- [~r/^\xFF$/, ~r/^\o{377}$/] do
        assert_raise ArgumentError, ~r/requires the \/u \(unicode\) modifier/, fn ->
          Strategy.from_regex(pattern, [])
        end
      end

      assert Enum.all?(Enum.take(Strategy.from_regex(~r/^\xFF$/u, []), 5), &(&1 == "ÿ"))

      assert_raise ArgumentError, "character class matches no characters", fn ->
        Strategy.from_regex(~r/^[a-z]$/, alphabet: "012")
      end
    end

    test "handles multiline strict anchors, fullmatch \\Z/backrefs, atomic \\R, tight boundary budgets, and plane noncharacters" do
      for pattern <- [
            ~r/^a(?<=\Aa)/m,
            ~r/(?=a\z)a$/m,
            ~r/a*(?=^b|c)b/,
            ~r/a(?:(?=^b)b|d)/,
            ~r/a(?:(?=\bb)b|d)/,
            ~r/(?:(?=a$)a|d)b/,
            ~r/^(?:(?=a)a\b)+$/,
            ~r/a\Z(?=\n)/,
            ~r/a\Z\n/,
            ~r/a(?<=\Ba)b/,
            ~r/(?=a)(?:a)?(?<=b)/,
            ~r/^\R\R$/,
            ~r/^\R\n$/,
            ~r/(?i:\R)\Z/,
            ~r/(*CRLF)\B\W(?s)a\Z/,
            ~r/^\n(?:\B|\B)\z/ms,
            ~r/(*ANY)^$$/ms,
            ~r/^(?:(?:b|c))*$/mu,
            ~r/(?>a|(b))(c)\2/,
            ~r/(?>(?<x>a)|(?<y>b))(?<z>c)\k<z>/
          ] do
        for str <- Enum.take(Strategy.from_regex(pattern, []), 25) do
          assert Regex.match?(pattern, str),
                 "expected #{inspect(str)} to match #{inspect(pattern)}"
        end
      end

      assert Enum.all?(
               Enum.take(Strategy.from_regex(~r/(?=a)a\Z/, fullmatch?: true), 20),
               &(&1 == "a")
             )

      for str <- Enum.take(Strategy.from_regex(~r/\B(a?)\g{-1}/, fullmatch?: true), 20) do
        assert Regex.match?(~r/\A(?:\B(a?)\g{-1})\z/, str)
      end

      for str <- Enum.take(Strategy.from_regex(~r/\B[a-z]*[0-9]*a\B/, max_length: 3), 20) do
        assert String.length(str) <= 3
        assert Regex.match?(~r/\B[a-z]*[0-9]*a\B/, str)
      end

      for {pattern, max_len} <- [
            {~r/\b\R\b/, 2},
            {~r/\b(?:!|a{10})\b/, 2}
          ] do
        assert_raise ArgumentError, ~r/max_length=#{max_len}/, fn ->
          Strategy.from_regex(pattern, max_length: max_len)
        end
      end

      case :re.compile("\\p{NChar}", [:unicode, :ucp]) do
        {:ok, _} ->
          {:ok, set} = Unicode.property("NChar")
          assert IntervalSet.member?(set, 0x4F_FFE)

        {:error, _} ->
          :ok
      end
    end

    property "compositional differential fuzzing against PCRE2" do
      atoms = [
        "a",
        "b",
        "!",
        "\\n",
        "\\r\\n",
        "\\d",
        "\\w",
        "\\W",
        ".",
        "[a-b]",
        "\\R",
        "ab",
        "a!"
      ]

      lb_atoms = ["a", "b", "!", "a\\n", "a\\r\\n", "\\w", "\\W", "ab", "foo"]
      anchors = ["", "^", "$", "\\A", "\\z", "\\Z", "\\b", "\\B"]

      leaf_gen =
        StreamData.one_of([
          StreamData.member_of(atoms),
          StreamData.member_of(anchors)
        ])

      piece_gen =
        StreamData.one_of([
          StreamData.member_of(atoms),
          StreamData.member_of(anchors),
          StreamData.map(leaf_gen, &"(?=#{&1})"),
          StreamData.tuple(
            {StreamData.member_of(["", "^", "\\b", "\\B", "\\A"]), StreamData.member_of(lb_atoms),
             StreamData.member_of(["", "$", "\\b"])}
          )
          |> StreamData.map(fn {p, b, s} -> "(?<=#{p}#{b}#{s})" end),
          StreamData.tuple({leaf_gen, leaf_gen})
          |> StreamData.map(fn {b1, b2} -> "(?:#{b1}|#{b2})" end),
          StreamData.tuple({
            StreamData.member_of(["a", "b", "!", "\\w", "(?=a)a", "(?=a)a\\b", "\\R"]),
            StreamData.member_of(["?", "*", "+", "{1,2}", "{0,2}"])
          })
          |> StreamData.map(fn {sub, q} -> "(?:#{sub})#{q}" end),
          StreamData.tuple({StreamData.member_of(["i", "m", "-m", "s"]), leaf_gen})
          |> StreamData.map(fn {fl, sub} -> "(?#{fl}:#{sub})" end)
        ])

      pattern_gen =
        StreamData.tuple({
          StreamData.member_of(["", "", "(*CRLF)", "(*ANYCRLF)", "(*CR)", "(*ANY)", "(*NUL)"]),
          StreamData.member_of(["", "m", "i", "s", "im", "ms", "u"]),
          StreamData.member_of(["", "^", "\\A", "\\b", "\\B"]),
          StreamData.list_of(piece_gen, min_length: 1, max_length: 3),
          StreamData.member_of(["", "$", "\\z", "\\Z", "\\b", "\\B"]),
          StreamData.boolean(),
          StreamData.member_of([nil, nil, 3, 5])
        })

      check all {verb, flags, lead, pieces, trail, fullmatch?, max_length} <- pattern_gen,
                max_runs: 120 do
        body_source = lead <> Enum.join(pieces) <> trail
        source = verb <> body_source

        with {:ok, regex} <- Regex.compile(source, flags) do
          opts =
            [fullmatch?: fullmatch?] ++
              if(max_length, do: [max_length: max_length], else: [])

          check_regex =
            if fullmatch? do
              Regex.compile!(verb <> "\\A(?:" <> body_source <> ")\\z", flags)
            else
              regex
            end

          try do
            for str <- Enum.take(Strategy.from_regex(regex, opts), 8) do
              assert Regex.match?(check_regex, str),
                     "expected #{inspect(str)} to match #{inspect(check_regex)} (source=#{inspect(source)}, opts=#{inspect(opts)})"

              if max_length do
                assert String.length(str) <= max_length
              end
            end
          rescue
            ArgumentError -> :ok
            MoreStreamData.Exceptions.UnsupportedToken -> :ok
            StreamData.FilterTooNarrowError -> :ok
          end
        end
      end
    end
  end
end
