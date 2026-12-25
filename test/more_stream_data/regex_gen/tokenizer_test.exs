defmodule MoreStreamData.RegexGen.TokenizerTest do
  use ExUnit.Case

  alias MoreStreamData.Exceptions.UnsupportedToken
  alias MoreStreamData.RegexGen.Tokenizer

  test "parses empty string" do
    assert matches_tokens(~r//, [])
  end

  describe "special quantifiers" do
    test "tokenizes special quantifiers" do
      pattern = ~r/abc*d+e?f*?g+?h??/

      expected = [
        {:literal, ?a},
        :concat,
        {:literal, ?b},
        :concat,
        {:literal, ?c},
        {:quantifier, :star, :greedy},
        :concat,
        {:literal, ?d},
        {:quantifier, :plus, :greedy},
        :concat,
        {:literal, ?e},
        {:quantifier, :question, :greedy},
        :concat,
        {:literal, ?f},
        {:quantifier, :star, :lazy},
        :concat,
        {:literal, ?g},
        {:quantifier, :plus, :lazy},
        :concat,
        {:literal, ?h},
        {:quantifier, :question, :lazy}
      ]

      assert matches_tokens(pattern, expected)
    end

    test "tokenizes possessive quantifiers" do
      pattern = ~r/a*+b++c?+d{2}+e{1,3}+f{2,}+g{,3}+/

      expected = [
        {:literal, ?a},
        {:quantifier, :star, :possessive},
        :concat,
        {:literal, ?b},
        {:quantifier, :plus, :possessive},
        :concat,
        {:literal, ?c},
        {:quantifier, :question, :possessive},
        :concat,
        {:literal, ?d},
        {:quantifier, {2, 2}, :possessive},
        :concat,
        {:literal, ?e},
        {:quantifier, {1, 3}, :possessive},
        :concat,
        {:literal, ?f},
        {:quantifier, {2, nil}, :possessive},
        :concat,
        {:literal, ?g},
        {:quantifier, {0, 3}, :possessive}
      ]

      assert matches_tokens(pattern, expected)
    end
  end

  describe "concrete repetition ranges" do
    test "ignores when '{' is a literal character" do
      pattern = ~r/ab{cd/

      expected = [
        {:literal, ?a},
        :concat,
        {:literal, ?b},
        :concat,
        {:literal, ?{},
        :concat,
        {:literal, ?c},
        :concat,
        {:literal, ?d}
      ]

      assert matches_tokens(pattern, expected)
    end

    test "treats '{}' and '{,}' and unanchored braces followed by quantifiers as literals" do
      assert matches_tokens(~r/a{}/, [
               {:literal, ?a},
               :concat,
               {:literal, ?{},
               :concat,
               {:literal, ?}}
             ])

      assert matches_tokens(~r/a{,}/, [
               {:literal, ?a},
               :concat,
               {:literal, ?{},
               :concat,
               {:literal, ?,},
               :concat,
               {:literal, ?}}
             ])

      assert matches_tokens(~r/a{foo}b{3}/, [
               {:literal, ?a},
               :concat,
               {:literal, ?{},
               :concat,
               {:literal, ?f},
               :concat,
               {:literal, ?o},
               :concat,
               {:literal, ?o},
               :concat,
               {:literal, ?}},
               :concat,
               {:literal, ?b},
               {:quantifier, {3, 3}, :greedy}
             ])
    end

    test "tokenizes ranges as range tuple with min and max" do
      pattern = ~r/a{1,}b{,2}c{6}d{10,11}e{15,20}?ff{8}?gh{,50}?i{1,}?/

      expected = [
        {:literal, ?a},
        {:quantifier, {1, nil}, :greedy},
        :concat,
        {:literal, ?b},
        {:quantifier, {0, 2}, :greedy},
        :concat,
        {:literal, ?c},
        {:quantifier, {6, 6}, :greedy},
        :concat,
        {:literal, ?d},
        {:quantifier, {10, 11}, :greedy},
        :concat,
        {:literal, ?e},
        {:quantifier, {15, 20}, :lazy},
        :concat,
        {:literal, ?f},
        :concat,
        {:literal, ?f},
        {:quantifier, {8, 8}, :lazy},
        :concat,
        {:literal, ?g},
        :concat,
        {:literal, ?h},
        {:quantifier, {0, 50}, :lazy},
        :concat,
        {:literal, ?i},
        {:quantifier, {1, nil}, :lazy}
      ]

      assert matches_tokens(pattern, expected)
    end
  end

  describe "metadata" do
    test "includes '^' at the beginning of the pattern" do
      pattern = ~r/^[A-Z]+_[a-z]+/ |> Regex.source()

      expected = [
        :line_start,
        :concat,
        {:character_class, :positive, [{:range, {65, 90}}]},
        {:quantifier, :plus, :greedy},
        :concat,
        {:literal, 95},
        :concat,
        {:character_class, :positive, [{:range, {97, 122}}]},
        {:quantifier, :plus, :greedy}
      ]

      assert matches_tokens(pattern, expected)
    end

    test "includes '$' at the end of the pattern" do
      pattern = ~r/[A-Z]+_[a-z]+$/ |> Regex.source()

      expected = [
        {:character_class, :positive, [range: {?A, ?Z}]},
        {:quantifier, :plus, :greedy},
        :concat,
        {:literal, ?_},
        :concat,
        {:character_class, :positive, [range: {?a, ?z}]},
        {:quantifier, :plus, :greedy},
        :concat,
        :line_end
      ]

      assert matches_tokens(pattern, expected)
    end

    test "line delimiters in unions" do
      pattern = ~r/^a$|^b$/

      expected =
        [
          :line_start,
          :concat,
          {:literal, ?a},
          :concat,
          :line_end,
          :union,
          :line_start,
          :concat,
          {:literal, ?b},
          :concat,
          :line_end
        ]

      assert matches_tokens(pattern, expected)
    end

    test "treats '^' and '$' as literal characters when escaped" do
      pattern = ~r/^ab\^cd\$ef$/

      expected = [
        :line_start,
        :concat,
        {:literal, ?a},
        :concat,
        {:literal, ?b},
        :concat,
        {:literal, ?^},
        :concat,
        {:literal, ?c},
        :concat,
        {:literal, ?d},
        :concat,
        {:literal, ?$},
        :concat,
        {:literal, ?e},
        :concat,
        {:literal, ?f},
        :concat,
        :line_end
      ]

      assert matches_tokens(pattern, expected)
    end

    test "^ and $ in character class don't need to be escaped" do
      pattern = ~r/ab[c^$]+/

      expected = [
        {:literal, ?a},
        :concat,
        {:literal, ?b},
        :concat,
        {:character_class, :positive, [{:literal, ?c}, {:literal, ?^}, {:literal, ?$}]},
        {:quantifier, :plus, :greedy}
      ]

      assert matches_tokens(pattern, expected)
    end
  end

  describe "meta sequences" do
    test "are recognized inside and outside character classes" do
      pattern = ~r/(\w+)\s*[\d\w]+/

      expected = [
        :lparen,
        {:meta_sequence, :word},
        {:quantifier, :plus, :greedy},
        :rparen,
        :concat,
        {:meta_sequence, :space},
        {:quantifier, :star, :greedy},
        :concat,
        {:character_class, :positive, [{:meta_sequence, :digit}, {:meta_sequence, :word}]},
        {:quantifier, :plus, :greedy}
      ]

      assert matches_tokens(pattern, expected)
    end

    test "negative meta sequences are considered" do
      pattern = ~r/\w\W[^\S\D]/

      expected = [
        {:meta_sequence, :word},
        :concat,
        {:meta_sequence, :non_word},
        :concat,
        {:character_class, :negative,
         [{:meta_sequence, :non_space}, {:meta_sequence, :non_digit}]}
      ]

      assert matches_tokens(pattern, expected)
    end

    test "new blank special sequence are considered" do
      pattern = ~r/\h\H[\Ha]/

      expected = [
        {:meta_sequence, :blank},
        :concat,
        {:meta_sequence, :non_blank},
        :concat,
        {:character_class, :positive, [{:meta_sequence, :non_blank}, {:literal, ?a}]}
      ]

      assert matches_tokens(pattern, expected)
    end
  end

  describe "special characters" do
    test "utf8 characters are parsed as literals" do
      pattern = ~r/’/

      expected = [{:literal, ?’}]
      assert matches_tokens(pattern, expected)
    end

    test "\\x is parsed as literal hex including 1-digit and empty braces" do
      pattern = ~r/ab\x123\x{F}\x{Fa}\x0z\xF/

      expected = [
        {:literal, ?a},
        :concat,
        {:literal, ?b},
        :concat,
        {:literal, 0x12},
        :concat,
        {:literal, ?3},
        :concat,
        {:literal, 0xF},
        :concat,
        {:literal, 0xFA},
        :concat,
        {:literal, 0x0},
        :concat,
        {:literal, ?z},
        :concat,
        {:literal, 0xF}
      ]

      assert matches_tokens(pattern, expected)
    end

    test "union '|' and empty groups insert :empty properly" do
      assert matches_tokens(~r/^(|a)$/, [
               :line_start,
               :concat,
               :lparen,
               :empty,
               :union,
               {:literal, ?a},
               :rparen,
               :concat,
               :line_end
             ])

      assert matches_tokens(~r/|a/, [:empty, :union, {:literal, ?a}])
      assert matches_tokens(~r/a|/, [{:literal, ?a}, :union, :empty])
      assert matches_tokens(~r/a||b/, [{:literal, ?a}, :union, :empty, :union, {:literal, ?b}])
      assert matches_tokens(~r/(|)/, [:lparen, :empty, :union, :empty, :rparen])

      assert matches_tokens(~r/^a|$/, [
               :line_start,
               :concat,
               {:literal, ?a},
               :union,
               :empty,
               :concat,
               :line_end
             ])

      assert matches_tokens(~r/a()b/, [
               {:literal, ?a},
               :concat,
               :lparen,
               :empty,
               :rparen,
               :concat,
               {:literal, ?b}
             ])
    end

    test ". and | are parsed as special characters" do
      pattern = ~r/a.|.b/

      expected = [
        {:literal, ?a},
        :concat,
        :any_character,
        :union,
        :any_character,
        :concat,
        {:literal, ?b}
      ]

      assert matches_tokens(pattern, expected)
    end

    test "escaping \\ does not consider the next character special" do
      pattern = ~r/\\./
      expected = [{:literal, ?\\}, :concat, :any_character]
      assert matches_tokens(pattern, expected)
    end

    test "escaping [ and ] does not create a character_class" do
      pattern = ~r/a\[a-z\]/

      expected = [
        {:literal, ?a},
        :concat,
        {:literal, ?[},
        :concat,
        {:literal, ?a},
        :concat,
        {:literal, ?-},
        :concat,
        {:literal, ?z},
        :concat,
        {:literal, ?]}
      ]

      assert matches_tokens(pattern, expected)
    end

    test ". and | are escaped in character classes" do
      pattern = ~r/[.|a]*/
      pattern2 = ~r/[\.\|a]*/

      expected = [
        {:character_class, :positive, [{:literal, ?.}, {:literal, ?|}, {:literal, ?a}]},
        {:quantifier, :star, :greedy}
      ]

      assert matches_tokens(pattern, expected)
      assert matches_tokens(pattern2, expected)
    end

    test "negative character class with reversed range raises" do
      assert_raise UnsupportedToken,
                   "Unsupported token '9-0' (character range in wrong order)",
                   fn -> Tokenizer.tokenize("[^9-0]") end
    end

    test "escaped '-' in character class is parsed as literal" do
      regex = ~r/[\-]/
      assert matches_tokens(regex, [{:character_class, :positive, [{:literal, ?-}]}])
    end

    test "'-' at the end of the character class is parsed as literal" do
      pattern = ~r/[\s.-]/

      assert matches_tokens(pattern, [
               {:character_class, :positive,
                [{:meta_sequence, :space}, {:literal, ?.}, {:literal, ?-}]}
             ])
    end

    test "']' at the start of positive and negative character classes is parsed as literal" do
      assert matches_tokens(~r/[]a]/, [
               {:character_class, :positive, [{:literal, ?]}, {:literal, ?a}]}
             ])

      assert matches_tokens(~r/[^]a]/, [
               {:character_class, :negative, [{:literal, ?]}, {:literal, ?a}]}
             ])
    end

    test "hex escapes and escaped range endpoints work inside character classes" do
      assert matches_tokens(~r/[\x20\x{41}]/, [
               {:character_class, :positive, [{:literal, 0x20}, {:literal, 0x41}]}
             ])

      assert matches_tokens(~r/[\x20-\x22]/, [
               {:character_class, :positive, [{:range, {0x20, 0x22}}]}
             ])

      assert matches_tokens(~r/[A-\]]/, [
               {:character_class, :positive, [{:range, {?A, ?]}}]}
             ])

      assert matches_tokens(~r/[\t-z]/, [
               {:character_class, :positive, [{:range, {?\t, ?z}}]}
             ])

      assert matches_tokens(~r/[\--a]/, [
               {:character_class, :positive, [{:range, {?-, ?a}}]}
             ])
    end

    test "POSIX character classes are parsed inside character classes" do
      assert matches_tokens(~r/[[:digit:]_]/, [
               {:character_class, :positive, [{:range, {?0, ?9}}, {:literal, ?_}]}
             ])

      assert matches_tokens(~r/[[:alpha:]]/, [
               {:character_class, :positive, [{:range, {?A, ?Z}}, {:range, {?a, ?z}}]}
             ])
    end

    test "octal escapes and \\Q...\\E literal quoting are tokenized accurately" do
      assert matches_tokens(~r/\012\o{101}/, [
               {:literal, 0o12},
               :concat,
               {:literal, 0o101}
             ])

      assert matches_tokens(~r/[\012\o{101}]/, [
               {:character_class, :positive, [{:literal, 0o12}, {:literal, 0o101}]}
             ])

      assert matches_tokens(~r/\Qa.b[1]+\E/, [
               {:literal, ?a},
               :concat,
               {:literal, ?.},
               :concat,
               {:literal, ?b},
               :concat,
               {:literal, ?[},
               :concat,
               {:literal, ?1},
               :concat,
               {:literal, ?]},
               :concat,
               {:literal, ?+}
             ])
    end

    test "\\Q...\\E and stray \\E work inside and outside character classes" do
      assert matches_tokens(~r/^a\Eb$/, [
               :line_start,
               :concat,
               {:literal, ?a},
               :concat,
               {:literal, ?b},
               :concat,
               :line_end
             ])

      assert matches_tokens(~r/[a\Eb]/, [
               {:character_class, :positive, [{:literal, ?a}, {:literal, ?b}]}
             ])

      assert matches_tokens(~r/[\Qa\E-z]/, [
               {:character_class, :positive, [{:range, {?a, ?z}}]}
             ])

      assert matches_tokens(~r/[a-\Qz\E]/, [
               {:character_class, :positive, [{:range, {?a, ?z}}]}
             ])

      assert matches_tokens(~r/[\Qab\E-z]/, [
               {:character_class, :positive, [{:literal, ?a}, {:range, {?b, ?z}}]}
             ])

      assert matches_tokens(~r/[a-\Qxy\E]/, [
               {:character_class, :positive, [{:range, {?a, ?x}}, {:literal, ?y}]}
             ])

      assert matches_tokens(~r/[\Qa-\Ez]/, [
               {:character_class, :positive, [{:literal, ?a}, {:literal, ?-}, {:literal, ?z}]}
             ])

      assert matches_tokens(~r/[a\Q-z\E]/, [
               {:character_class, :positive, [{:literal, ?a}, {:literal, ?-}, {:literal, ?z}]}
             ])

      assert matches_tokens(~r/[a-\Q\Ez]/, [
               {:character_class, :positive, [{:range, {?a, ?z}}]}
             ])

      assert matches_tokens(~r/[\Q\E]]/, [
               {:character_class, :positive, [{:literal, ?]}]}
             ])

      assert matches_tokens(~r/[^\Q\E]a]/, [
               {:character_class, :negative, [{:literal, ?]}, {:literal, ?a}]}
             ])

      assert matches_tokens(~r/[\E]a]/, [
               {:character_class, :positive, [{:literal, ?]}, {:literal, ?a}]}
             ])
    end

    test "[\\b] inside character class is backspace and non-zero octal escapes are tokenized" do
      assert matches_tokens(~r/[\b]/, [{:character_class, :positive, [{:literal, ?\b}]}])

      assert matches_tokens(~r/[\b-\n]/, [
               {:character_class, :positive, [{:range, {?\b, ?\n}}]}
             ])

      assert matches_tokens(~r/[\101\7\1-\5]/, [
               {:character_class, :positive, [{:literal, ?A}, {:literal, 7}, {:range, {1, 5}}]}
             ])

      assert matches_tokens(~r/\100\12/, [
               {:literal, ?@},
               :concat,
               {:literal, ?\n}
             ])

      assert matches_tokens(~r/(a)\10/, [
               :lparen,
               {:literal, ?a},
               :rparen,
               :concat,
               {:literal, 8}
             ])
    end
  end

  describe "character ranges" do
    test "are not parsed outside of character class" do
      pattern = ~r/a-z/
      expected = [{:literal, ?a}, :concat, {:literal, ?-}, :concat, {:literal, ?z}]
      assert matches_tokens(pattern, expected)
    end

    test "are converted to range inside character class" do
      pattern = ~r/0x[\dA-Fa-f]+/

      expected = [
        {:literal, ?0},
        :concat,
        {:literal, ?x},
        :concat,
        {:character_class, :positive,
         [{:meta_sequence, :digit}, {:range, {?A, ?F}}, {:range, {?a, ?f}}]},
        {:quantifier, :plus, :greedy}
      ]

      assert matches_tokens(pattern, expected)
    end

    test "raises when range is out of order" do
      assert_raise UnsupportedToken,
                   "Unsupported token 'z-a' (character range in wrong order)",
                   fn -> Tokenizer.tokenize("[z-a]") end
    end
  end

  describe "non-printable characters" do
    test "useless escaping a character returns an error" do
      assert_raise UnsupportedToken, "Unsupported token '\\m' (unknown escaped symbol)", fn ->
        Tokenizer.tokenize("\\m")
      end
    end

    test "are tokenized as literals with their ASCII value" do
      pattern = ~r/\v\V\t\a\cM[\0\r\n\f\cm\e]/

      expected = [
        {:meta_sequence, :vertical_space},
        :concat,
        {:meta_sequence, :non_vertical_space},
        :concat,
        {:literal, ?\t},
        :concat,
        {:literal, ?\a},
        :concat,
        {:literal, ?\r},
        :concat,
        {:character_class, :positive,
         [
           {:literal, ?\0},
           {:literal, ?\r},
           {:literal, ?\n},
           {:literal, ?\f},
           {:literal, ?\r},
           {:literal, ?\e}
         ]}
      ]

      assert matches_tokens(pattern, expected)
    end
  end

  describe "groups" do
    test "discard comments" do
      pattern = ~r/\d(?# this is a digit )[a-z]+(?# and these are spaces)e/

      expected = [
        {:meta_sequence, :digit},
        :concat,
        {:character_class, :positive, [range: {?a, ?z}]},
        {:quantifier, :plus, :greedy},
        :concat,
        {:literal, ?e}
      ]

      assert matches_tokens(pattern, expected)

      assert matches_tokens(~r/a(?# comment \)b/, [{:literal, ?a}, :concat, {:literal, ?b}])
    end

    test "discard non-capturing and named group information" do
      pattern = ~r/ab(?:c)(?<de>fg)(?P<hi>jk)/

      expected = [
        {:literal, ?a},
        :concat,
        {:literal, ?b},
        :concat,
        :lparen,
        {:literal, ?c},
        :rparen,
        :concat,
        :lparen,
        {:literal, ?f},
        :concat,
        {:literal, ?g},
        :rparen,
        :concat,
        :lparen,
        {:literal, ?j},
        :concat,
        {:literal, ?k},
        :rparen
      ]

      assert matches_tokens(pattern, expected)
    end

    test "trailing and union-adjacent negative lookarounds do not leave dangling :concat" do
      assert matches_tokens(~r/a(?!b)/, [
               {:literal, ?a},
               {:non_token, :negative_lookahead}
             ])

      assert matches_tokens(~r/(a(?!b)|c)/, [
               :lparen,
               {:literal, ?a},
               {:non_token, :negative_lookahead},
               :union,
               {:literal, ?c},
               :rparen
             ])

      assert matches_tokens(~r/(?![)])a/, [
               {:non_token, :negative_lookahead},
               {:literal, ?a}
             ])

      assert matches_tokens(~r/(?![]a)b])c/, [
               {:non_token, :negative_lookahead},
               {:literal, ?c}
             ])

      assert matches_tokens(~r/(?![[:alpha:])])1/, [
               {:non_token, :negative_lookahead},
               {:literal, ?1}
             ])

      assert matches_tokens(~r/(?!a\Q)\Eb)c/, [
               {:non_token, :negative_lookahead},
               {:literal, ?c}
             ])
    end

    test "negative lookbehind returns non_token" do
      pattern = ~r/a(?<!b)c/

      expected = [
        {:literal, ?a},
        :concat,
        {:non_token, :negative_lookbehind},
        {:literal, ?c}
      ]

      assert matches_tokens(pattern, expected)
    end

    test "negative lookahead returns non_token" do
      pattern = ~r/^(?!a|b)\w[-\w_]*$/

      expected = [
        :line_start,
        :concat,
        {:non_token, :negative_lookahead},
        {:meta_sequence, :word},
        :concat,
        {:character_class, :positive, [literal: ?-, meta_sequence: :word, literal: ?_]},
        {:quantifier, :star, :greedy},
        :concat,
        :line_end
      ]

      assert matches_tokens(pattern, expected)
    end
  end

  describe "unsupported options" do
    test "positive lookahead raises" do
      pattern = ~r/a(?=b)c/ |> Regex.source()

      assert_raise UnsupportedToken, "Unsupported token '(?=' (positive lookahead)", fn ->
        Tokenizer.tokenize(pattern)
      end
    end

    test "positive lookbehind raises" do
      pattern = ~r/a(?<=b)c/ |> Regex.source()

      assert_raise UnsupportedToken, "Unsupported token '(?<=' (positive lookbehind)", fn ->
        Tokenizer.tokenize(pattern)
      end
    end

    test "recursive references raises" do
      for pat <- [~r/(\d+)\1/, ~r/(\d+)\g1/, ~r/(?<a>\d+)\k<a>/, ~r/(?<a>\d+)\k{a}/] do
        assert_raise UnsupportedToken,
                     ~r/Unsupported token '\\[1|g|k]' \(recursive reference\)/,
                     fn -> Tokenizer.tokenize(Regex.source(pat)) end
      end
    end

    test "word boundary '\\b' and '\\B' raise" do
      assert_raise UnsupportedToken, "Unsupported token '\\b' (word boundary)", fn ->
        Tokenizer.tokenize(~r/[a-z]\b[a-z]+/ |> Regex.source())
      end

      assert_raise UnsupportedToken, "Unsupported token '\\B' (non-word boundary)", fn ->
        Tokenizer.tokenize(~r/[a-z]\B[a-z]+/ |> Regex.source())
      end
    end

    test "inline modifiers, PCRE verbs, and Python backreferences raise UnsupportedToken" do
      assert_raise UnsupportedToken, ~r/unsupported group or inline modifier/, fn ->
        Tokenizer.tokenize("(?i)abc")
      end

      assert_raise UnsupportedToken, ~r/PCRE verb \/ newline mode setting/, fn ->
        Tokenizer.tokenize("(*ANYCRLF)abc")
      end

      assert_raise UnsupportedToken, ~r/recursive reference/, fn ->
        Tokenizer.tokenize("(?P<x>a)(?P=x)")
      end
    end

    test "non-ASCII invalid range and escape raise valid UTF-8 UnsupportedToken" do
      assert_raise UnsupportedToken,
                   "Unsupported token 'é-á' (character range in wrong order)",
                   fn -> Tokenizer.tokenize("[é-á]") end

      assert_raise UnsupportedToken,
                   "Unsupported token '\\é' (unknown escaped symbol)",
                   fn -> Tokenizer.tokenize("\\é") end
    end
  end

  describe "atomic group" do
    test "single atomic group" do
      pattern = ~r/a(?>b)c/ |> Regex.source()

      expected = [
        {:literal, ?a},
        :concat,
        :lparen,
        {:literal, ?b},
        :rparen,
        :concat,
        {:literal, ?c}
      ]

      assert matches_tokens(pattern, expected)
    end

    test "keeps only first matching case" do
      pattern = ~r/a(?>a[a-z]+|b|cdefg)h/

      expected = [
        {:literal, ?a},
        :concat,
        :lparen,
        {:literal, ?a},
        :concat,
        {:character_class, :positive, [range: {?a, ?z}]},
        {:quantifier, :plus, :greedy},
        :rparen,
        :concat,
        {:literal, ?h}
      ]

      assert matches_tokens(pattern, expected)
    end

    test "handles nested groups and escaped pipe inside atomic group" do
      assert matches_tokens(~r/(?>a|(b))/, [:lparen, {:literal, ?a}, :rparen])

      assert matches_tokens(~r/(?>(a|b)|c)/, [
               :lparen,
               :lparen,
               {:literal, ?a},
               :union,
               {:literal, ?b},
               :rparen,
               :rparen
             ])

      assert matches_tokens(~r/(?>a\|b)/, [
               :lparen,
               {:literal, ?a},
               :concat,
               {:literal, ?|},
               :concat,
               {:literal, ?b},
               :rparen
             ])

      assert matches_tokens(~r/(?>[]a|b])/, [
               :lparen,
               {:character_class, :positive,
                [{:literal, ?]}, {:literal, ?a}, {:literal, ?|}, {:literal, ?b}]},
               :rparen
             ])

      assert matches_tokens(~r/(?>[^]a|b])/, [
               :lparen,
               {:character_class, :negative,
                [{:literal, ?]}, {:literal, ?a}, {:literal, ?|}, {:literal, ?b}]},
               :rparen
             ])

      assert matches_tokens(~r/(?>[[:alpha:]|])/, [
               :lparen,
               {:character_class, :positive,
                [{:range, {?A, ?Z}}, {:range, {?a, ?z}}, {:literal, ?|}]},
               :rparen
             ])

      assert matches_tokens(~r/(?>a\Q|\Eb)/, [
               :lparen,
               {:literal, ?a},
               :concat,
               {:literal, ?|},
               :concat,
               {:literal, ?b},
               :rparen
             ])
    end
  end

  defp matches_tokens(pattern, expected) when is_struct(pattern, Regex) do
    matches_tokens(Regex.source(pattern), expected)
  end

  defp matches_tokens(pattern, expected) when is_binary(pattern) do
    assert expected == Tokenizer.tokenize(pattern)
  end
end
