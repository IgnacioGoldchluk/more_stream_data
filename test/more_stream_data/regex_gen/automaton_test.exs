defmodule MoreStreamData.RegexGen.AutomatonTest do
  use ExUnit.Case

  alias MoreStreamData.RegexGen.{AST, Automaton, Tokenizer}

  defp default_opts(regex_opts \\ []) do
    [
      character_set: :printable,
      fullmatch?: false,
      alphabet: nil,
      max_length: nil,
      regex_opts: regex_opts,
      newline: :lf,
      bsr: :unicode
    ]
  end

  describe "compile/4 and to_stream_data/2" do
    test "intersects multiple chained lookaheads constructively" do
      ast =
        "(?=.*[A-Z])(?=.*[a-z])(?=.*\\d)[A-Za-z\\d]{6,10}" |> Tokenizer.tokenize() |> AST.parse()

      {:ok, dfa} = Automaton.compile(ast, default_opts(), true, true)
      assert Automaton.min_length(dfa) == 6

      regex = ~r/^(?=.*[A-Z])(?=.*[a-z])(?=.*\d)[A-Za-z\d]{6,10}$/

      for cps <- Enum.take(Automaton.to_stream_data(dfa, 8), 30) do
        str = to_string(cps)
        assert String.length(str) in 6..8
        assert Regex.match?(regex, str)
      end
    end

    test "detects statically unsatisfiable lookarounds and boundaries" do
      for pattern <- ["(?=a)b", "(?=\\d+)[a-z]+", "\\w\\b\\w", "a(?<=b)"] do
        ast = pattern |> Tokenizer.tokenize() |> AST.parse()
        assert {:error, :unsatisfiable} = Automaton.compile(ast, default_opts(), true, true)
      end
    end

    test "raises ArgumentError when max_length is below DFA min_length" do
      ast = "(?=.*[A-Z])[A-Za-z]{8}" |> Tokenizer.tokenize() |> AST.parse()
      {:ok, dfa} = Automaton.compile(ast, default_opts(), true, true)

      assert_raise ArgumentError, ~r/max_length=5/, fn ->
        Automaton.to_stream_data(dfa, 5)
      end
    end

    test "enforces guards across lookaround split points and nested lookarounds" do
      for unsat <- [
            "a\\b(?=b)b",
            "ax(?=b)^b",
            "(?:(?=a)a)^b",
            "$(?=a)a",
            "a(?<=a)^",
            "foo(?=^bar)bar",
            "foo(?<=foo$)bar"
          ] do
        ast = unsat |> Tokenizer.tokenize() |> AST.parse()

        assert {:error, :unsatisfiable} =
                 Automaton.compile(ast, default_opts([:multiline]), false, false),
               "expected #{inspect(unsat)} to be unsatisfiable"
      end

      for {pattern, regex, regex_opts} <- [
            {"a\\B(?=b)b", ~r/a\B(?=b)b/, []},
            {"(?:(?=a)a)\\Bb", ~r/(?:(?=a)a)\Bb/, []},
            {"foo\\n(?=^bar)bar", ~r/foo\n(?=^bar)bar/m, [:multiline]},
            {"foo(?<=foo$)\\nbar", ~r/foo(?<=foo$)\nbar/m, [:multiline]}
          ] do
        ast = pattern |> Tokenizer.tokenize() |> AST.parse()
        assert {:ok, dfa} = Automaton.compile(ast, default_opts(regex_opts), false, false)

        for cps <- Enum.take(Automaton.to_stream_data(dfa, nil), 10) do
          assert Regex.match?(regex, to_string(cps))
        end
      end
    end

    test "enforces exact CRLF multiline anchors in (*CRLF) mode" do
      crlf_opts = Keyword.merge(default_opts([:multiline]), newline: :crlf)

      for unsat <- ["a\\n^b", "a\\r^b", "a$\\nb"] do
        ast = unsat |> Tokenizer.tokenize() |> AST.parse()
        assert {:error, :unsatisfiable} = Automaton.compile(ast, crlf_opts, false, false)
      end

      for {pattern, regex} <- [
            {"a\\r\\n^b", ~r/(*CRLF)a\r\n^b/m},
            {"a$\\r\\nb", ~r/(*CRLF)a$\r\nb/m}
          ] do
        ast = pattern |> Tokenizer.tokenize() |> AST.parse()
        assert {:ok, dfa} = Automaton.compile(ast, crlf_opts, false, false)

        for cps <- Enum.take(Automaton.to_stream_data(dfa, nil), 10) do
          assert Regex.match?(regex, to_string(cps))
        end
      end
    end
  end
end
