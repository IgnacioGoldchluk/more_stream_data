defmodule MoreStreamData.RegexGen.ASTTest do
  use ExUnit.Case

  alias MoreStreamData.RegexGen.{AST, Tokenizer}

  describe "parse" do
    test "parses multiple unions into flat n-ary union" do
      pattern = ~r/a|b|c/

      expected =
        {:union, [{:literal, ~c"a"}, {:literal, ~c"b"}, {:literal, ~c"c"}]}

      assert matches_ast(pattern, expected)
    end

    test "converts meta characters to AST" do
      pattern = ~r/.\d?[A-Z]/

      expected =
        {:concat,
         [
           :any_character,
           {:quantifier, :question, :greedy, {:meta_sequence, :digit}},
           {:character_class, :positive, [range: {65, 90}]}
         ]}

      assert matches_ast(pattern, expected)
    end

    test "converts a tokenized regex to an AST" do
      pattern = ~r/a(a|b)+/

      expected =
        {:concat,
         [
           {:literal, ~c"a"},
           {:quantifier, :plus, :greedy, {:union, [{:literal, ~c"a"}, {:literal, ~c"b"}]}}
         ]}

      assert matches_ast(pattern, expected)
    end

    test "collapses sequences of literals" do
      pattern = ~r/ab(cd)*/

      expected =
        {:concat, [{:literal, ~c"ab"}, {:quantifier, :star, :greedy, {:literal, ~c"cd"}}]}

      assert matches_ast(pattern, expected)
    end

    test "collapses long sequence of literals" do
      pattern = ~r/abcdefg[^ab]/

      expected =
        {:concat,
         [
           {:literal, ~c"abcdefg"},
           {:character_class, :negative, [{:literal, ?a}, {:literal, ?b}]}
         ]}

      assert matches_ast(pattern, expected)
    end

    test "collapses literals after anchors and meta sequences" do
      assert matches_ast(~r/^abcdefg/, {:concat, [:line_start, {:literal, ~c"abcdefg"}]})

      assert matches_ast(
               ~r/\dabcdefg/,
               {:concat, [{:meta_sequence, :digit}, {:literal, ~c"abcdefg"}]}
             )
    end

    test "parses empty unions and empty groups" do
      assert matches_ast(~r/|a/, {:union, [:empty, {:literal, ~c"a"}]})
      assert matches_ast(~r/a|/, {:union, [{:literal, ~c"a"}, :empty]})
      assert matches_ast(~r/(|)/, {:union, [:empty, :empty]})
      assert matches_ast(~r/a()b/, {:literal, ~c"ab"})
      assert matches_ast(~r/()/, :empty)
    end

    test "parses scoped inline flags, captures, backrefs, lookarounds, boundaries, and \\p" do
      assert matches_ast(~r/(?i:ab)/, {:scoped_flags, [:caseless], [], {:literal, ~c"ab"}})

      assert matches_ast(
               ~r/(a)\1/,
               {:concat, [{:capture, 1, {:literal, ~c"a"}}, {:backref, 1}]}
             )

      assert matches_ast(
               ~r/a(?=b)/,
               {:concat, [{:literal, ~c"a"}, {:lookahead, :positive, {:literal, ~c"b"}}]}
             )

      assert matches_ast(
               ~r/(?<=a)b/,
               {:concat, [{:lookbehind, :positive, {:literal, ~c"a"}}, {:literal, ~c"b"}]}
             )

      assert matches_ast(
               ~r/\b\p{L}\Z/,
               {:concat,
                [:word_boundary, {:unicode_property, :positive, "L"}, :string_end_or_newline]}
             )
    end
  end

  defp matches_ast(pattern, expected) do
    assert expected == pattern |> Regex.source() |> Tokenizer.tokenize() |> AST.parse()
  end
end
