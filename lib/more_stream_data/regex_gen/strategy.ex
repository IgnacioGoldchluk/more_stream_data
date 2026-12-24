defmodule MoreStreamData.RegexGen.Strategy do
  @moduledoc false

  require Logger

  alias MoreStreamData.RegexGen.{AST, Tokenizer}
  alias MoreStreamData.Utils

  alias MoreStreamData.RegexGen.Tokenizer.{Metadata, Tokens}

  @word Enum.concat([Enum.to_list(?a..?z), Enum.to_list(?A..?Z), Enum.to_list(?0..?9), [?_]])
  @non_word 32..255
            |> Enum.filter(fn char ->
              String.printable?(<<char>>) and not Enum.member?(@word, char)
            end)

  @extended_ascii Enum.to_list(0..255)
  @extended_ascii_printable Enum.filter(@extended_ascii, &String.printable?(<<&1>>))

  @blanks [?\s, ?\t]
  @whitespace ~c"\r\n\t\v\f\s"

  @doc """
  Generates values for the given regex
  """
  @spec from_regex(String.t() | Regex.t(), Keyword.t()) :: StreamData.t(String.t())
  def from_regex(regex, opts) when is_struct(regex, Regex) do
    case opts[:max_length] do
      nil -> :ok
      n when is_integer(n) and n > 0 -> :ok
      invalid -> raise ArgumentError, "max_length must be a positive integer, got: #{invalid}"
    end

    options = parse_opts(regex, opts)

    if :unicode in options[:regex_opts] do
      Logger.warning(
        "unicode modifier (/u) is not supported yet; falling back to ASCII generation"
      )
    end

    source = Regex.source(regex)
    pattern = if(:extended in options[:regex_opts], do: remove_extended(source), else: source)

    tokens = Tokenizer.tokenize(pattern)
    {non_tokens, tokens} = split_tokens(tokens)

    tokens
    |> AST.parse()
    |> from_ast(options)
    |> StreamData.map(&to_string_and_metadata(&1, options))
    |> apply_caseless(options)
    |> apply_anchors(options)
    |> filter_if_zero_width_assertions(non_tokens, regex)
    |> filter_length(opts[:max_length])
  end

  def from_regex(regex, opts) when is_binary(regex), do: from_regex(Regex.compile!(regex), opts)

  defp parse_opts(regex, opts) do
    default = [character_set: :all]
    default |> Keyword.merge(opts) |> Keyword.put(:regex_opts, Regex.opts(regex))
  end

  defp from_ast(:empty, _), do: StreamData.constant([])
  defp from_ast({:literal, value}, _opts), do: StreamData.constant(value)

  defp from_ast({:union, {pat1, pat2}}, opts),
    do: StreamData.one_of([from_ast(pat1, opts), from_ast(pat2, opts)])

  defp from_ast({:concat, {left, right}}, opts) do
    StreamData.tuple({from_ast(left, opts), from_ast(right, opts)})
    |> StreamData.map(fn {l, r} -> to_list(l) ++ to_list(r) end)
  end

  # We still have to pass the modifiers to know what values to generate.
  # '/u' -> use :printable from StreamData instead of ascii
  defp from_ast({:meta_sequence, :word}, _), do: StreamData.member_of(@word)
  defp from_ast({:meta_sequence, :digit}, _), do: StreamData.integer(?0..?9)
  defp from_ast({:meta_sequence, :blank}, _), do: StreamData.member_of(@blanks)
  defp from_ast({:meta_sequence, :space}, _), do: StreamData.member_of(spaces())
  defp from_ast({:meta_sequence, :non_word}, _), do: StreamData.member_of(@non_word)
  defp from_ast({:meta_sequence, :vertical_space}, _), do: StreamData.member_of(verticals())

  defp from_ast({:meta_sequence, :non_vertical_space}, opts) do
    ascii_codepoint(opts[:character_set])
    |> StreamData.filter(&(&1 not in verticals()))
  end

  defp from_ast({:meta_sequence, :non_digit}, opts) do
    ascii_codepoint(opts[:character_set])
    |> StreamData.filter(&(&1 not in digit()))
  end

  defp from_ast({:meta_sequence, :non_blank}, opts) do
    ascii_codepoint(opts[:character_set]) |> StreamData.filter(&(&1 not in @blanks))
  end

  defp from_ast({:meta_sequence, :non_space}, opts) do
    ascii_codepoint(opts[:character_set]) |> StreamData.filter(&(&1 not in spaces()))
  end

  defp from_ast(:any_character, opts) do
    if :dotall in opts[:regex_opts] do
      ascii_codepoint(opts[:character_set])
    else
      ascii_codepoint(opts[:character_set])
      |> StreamData.filter(&(&1 not in newlines()))
    end
  end

  defp from_ast({:range, {low, high}}, _), do: StreamData.integer(low..high)

  defp from_ast({:character_class, :positive, set}, opts) do
    set |> Enum.map(&from_ast(&1, opts)) |> StreamData.one_of()
  end

  defp from_ast({:character_class, :negative, set}, opts) do
    base = all_values(opts[:character_set])
    excluded = all_values(set, base)

    excluded =
      if :caseless in opts[:regex_opts], do: expand_caseless(excluded), else: excluded

    allowed = MapSet.difference(base, excluded)

    if MapSet.size(allowed) == 0 do
      raise ArgumentError, "negative character class matches no characters"
    end

    StreamData.member_of(allowed)
  end

  defp from_ast({:quantifier, quantifier, _greedy_lazy, expression}, opts) do
    StreamData.list_of(from_ast(expression, opts), list_opts(quantifier, opts[:max_length]))
  end

  # Workaround for line/string delimiters
  defp from_ast(delimiter, _)
       when delimiter in [:line_start, :line_end, :string_start, :string_end] do
    StreamData.constant(delimiter)
  end

  defp list_opts(:star, nil), do: []
  defp list_opts(:plus, nil), do: [min_length: 1]
  defp list_opts(:question, _), do: [max_length: 1]
  defp list_opts({m, m}, _), do: [length: m]

  defp list_opts({m, n}, nil) do
    Keyword.reject([min_length: m, max_length: n], fn {_k, v} -> is_nil(v) end)
  end

  defp list_opts(:star, max_length), do: [max_length: max_length]
  defp list_opts(:plus, max_length), do: [min_length: 1, max_length: max_length]

  defp list_opts({m, n}, max_length) do
    if max_length < m do
      raise ArgumentError, "max_length=#{max_length} but regex requires at least #{m} characters"
    end

    n = if(is_nil(n), do: max_length, else: min(max_length, n))
    Keyword.reject([min_length: m, max_length: n], fn {_k, v} -> is_nil(v) end)
  end

  defp newlines, do: MapSet.new([?\n, ?\r])
  defp spaces, do: MapSet.new(@whitespace)
  defp verticals, do: MapSet.new([?\n, ?\v, ?\r, ?\f])
  defp digit, do: MapSet.new(?0..?9)

  defp all_values(classes, base) when is_list(classes) do
    classes |> Enum.map(&all_values(&1, base)) |> Enum.reduce(&MapSet.union/2)
  end

  defp all_values({:meta_sequence, :digit}, _base), do: digit()
  defp all_values({:meta_sequence, :non_digit}, base), do: not_values(digit(), base)
  defp all_values({:meta_sequence, :space}, _base), do: spaces()
  defp all_values({:meta_sequence, :non_space}, base), do: not_values(spaces(), base)
  defp all_values({:meta_sequence, :word}, _base), do: MapSet.new(@word)
  defp all_values({:meta_sequence, :non_word}, base), do: not_values(MapSet.new(@word), base)
  defp all_values({:meta_sequence, :blank}, _base), do: MapSet.new(@blanks)
  defp all_values({:meta_sequence, :non_blank}, base), do: not_values(MapSet.new(@blanks), base)
  defp all_values({:meta_sequence, :vertical_space}, _base), do: verticals()

  defp all_values({:meta_sequence, :non_vertical_space}, base),
    do: not_values(verticals(), base)

  defp all_values({:range, {low, high}}, _base), do: MapSet.new(low..high)
  defp all_values({:literal, val}, _base), do: MapSet.new([val])

  defp all_values(:printable), do: MapSet.new(@extended_ascii_printable)
  defp all_values(:all), do: MapSet.new(0..127)

  @spec not_values(MapSet.t(), MapSet.t()) :: MapSet.t()
  defp not_values(other, base), do: MapSet.difference(base, other)

  defp expand_caseless(set) do
    Enum.reduce(set, set, fn
      c, acc when c in ?a..?z -> MapSet.put(acc, c - 32)
      c, acc when c in ?A..?Z -> MapSet.put(acc, c + 32)
      _c, acc -> acc
    end)
  end

  # Modifiers and metadata
  defp apply_caseless(regex_metadata_gen, opts) do
    if :caseless in opts[:regex_opts] do
      StreamData.bind(regex_metadata_gen, fn {regex_val, metadata} ->
        StreamData.tuple({Utils.recase(regex_val), StreamData.constant(metadata)})
      end)
    else
      regex_metadata_gen
    end
  end

  defp apply_anchors(regex_metadata_gen, opts) do
    if is_nil(opts[:max_length]) do
      StreamData.bind(regex_metadata_gen, fn {regex_gen, metadata} ->
        StreamData.tuple({to_prepend(metadata, opts), to_append(metadata, opts)})
        |> StreamData.map(fn {prefix, suffix} -> Enum.join([prefix, regex_gen, suffix]) end)
      end)
    else
      StreamData.bind(regex_metadata_gen, fn {string, metadata} ->
        left_to_gen = max(0, opts[:max_length] - String.length(string))

        if left_to_gen == 0 do
          StreamData.constant(string)
        else
          StreamData.integer(0..left_to_gen)
          |> StreamData.bind(fn chars_to_prepend ->
            chars_to_append = max(0, left_to_gen - chars_to_prepend)

            to_prepend =
              if(chars_to_prepend == 0,
                do: StreamData.constant(""),
                else: to_prepend(metadata, opts)
              )

            to_append =
              if(chars_to_append == 0,
                do: StreamData.constant(""),
                else: to_append(metadata, opts)
              )

            StreamData.tuple({to_prepend, to_append})
            |> StreamData.map(fn {prefix, suffix} ->
              Enum.join([
                # Keep at most chars_to_prepend from the end
                prefix |> String.slice(-chars_to_prepend, chars_to_prepend),
                string,
                # Keep at most chars_to_append from the beginning
                # This is because we have to respect line breaks, so the newlines
                # next to the string are the last thing to be removed
                suffix |> String.slice(0, chars_to_append)
              ])
            end)
          end)
        end
      end)
    end
  end

  # Prepend cases
  # anchor_start?: true -> can't add anything
  # line_start?: true -> can add lines
  # both false -> can add anything
  defp to_prepend(%Metadata{anchor_start?: true}, _), do: StreamData.constant("")

  defp to_prepend(%Metadata{line_start?: true}, opts) do
    StreamData.list_of(ascii_string(opts[:character_set]))
    |> StreamData.map(fn
      [] -> ""
      lines -> Enum.join(lines, "\n") <> "\n"
    end)
  end

  defp to_prepend(%Metadata{}, opts), do: ascii_string(opts[:character_set])

  # Same case as prepend
  defp to_append(%Metadata{anchor_end?: true}, _), do: StreamData.constant("")

  defp to_append(%Metadata{line_end?: true}, opts) do
    StreamData.list_of(ascii_string(opts[:character_set]))
    |> StreamData.map(fn
      [] -> ""
      lines -> "\n" <> Enum.join(lines, "\n")
    end)
  end

  defp to_append(%Metadata{}, opts), do: ascii_string(opts[:character_set])

  def remove_extended(pattern) when is_binary(pattern) do
    pattern |> strip_ext(:normal, []) |> IO.iodata_to_binary()
  end

  defp strip_ext(<<>>, _state, acc), do: Enum.reverse(acc)

  # Inline comment (?#...) — keep verbatim until closing ')'
  defp strip_ext(<<?), rest::binary>>, :inline_comment, acc) do
    strip_ext(rest, :normal, [?) | acc])
  end

  defp strip_ext(<<chr, rest::binary>>, :inline_comment, acc) do
    strip_ext(rest, :inline_comment, [chr | acc])
  end

  # Line comment #...\n — discard until newline
  defp strip_ext(<<?\n, rest::binary>>, :comment, acc) do
    strip_ext(rest, :normal, acc)
  end

  defp strip_ext(<<_, rest::binary>>, :comment, acc) do
    strip_ext(rest, :comment, acc)
  end

  # Inside character class [...] — keep everything verbatim (including #, \n, whitespace)
  # Handle escaped characters like \] and \\ so \] does not exit :class prematurely
  defp strip_ext(<<?\\, chr, rest::binary>>, :class, acc) do
    strip_ext(rest, :class, [chr, ?\\ | acc])
  end

  defp strip_ext(<<?], rest::binary>>, :class, acc) do
    strip_ext(rest, :normal, [?] | acc])
  end

  defp strip_ext(<<chr, rest::binary>>, :class, acc) do
    strip_ext(rest, :class, [chr | acc])
  end

  # Normal state
  # '#' can be added directly since it has no special meaning outside /x mode
  defp strip_ext(<<?\\, ?#, rest::binary>>, :normal, acc) do
    strip_ext(rest, :normal, [?# | acc])
  end

  # Escaped whitespace in /x mode is a literal whitespace character
  defp strip_ext(<<?\\, ws, rest::binary>>, :normal, acc) when ws in @whitespace do
    strip_ext(rest, :normal, [ws | acc])
  end

  # Preserve any other escaped character (including \\, \[, \], \d, etc.)
  defp strip_ext(<<?\\, chr, rest::binary>>, :normal, acc) do
    strip_ext(rest, :normal, [chr, ?\\ | acc])
  end

  # Special case for (?#...), will be deleted later by the tokenizer
  defp strip_ext("(?#" <> rest, :normal, acc) do
    strip_ext(rest, :inline_comment, ["(?#" | acc])
  end

  # Enter character class (handle leading ']' right after '[' or '[^')
  defp strip_ext("[^]" <> rest, :normal, acc) do
    strip_ext(rest, :class, ["[^]" | acc])
  end

  defp strip_ext("[]" <> rest, :normal, acc) do
    strip_ext(rest, :class, ["[]" | acc])
  end

  defp strip_ext(<<?[, rest::binary>>, :normal, acc) do
    strip_ext(rest, :class, [?[ | acc])
  end

  # Comment, ignore until newline
  defp strip_ext(<<?#, rest::binary>>, :normal, acc) do
    strip_ext(rest, :comment, acc)
  end

  # Whitespace outside of class, delete
  defp strip_ext(<<char, rest::binary>>, :normal, acc) when char in @whitespace do
    strip_ext(rest, :normal, acc)
  end

  # Anything else is kept
  defp strip_ext(<<chr, rest::binary>>, :normal, acc) do
    strip_ext(rest, :normal, [chr | acc])
  end

  defp ascii_string(:all), do: StreamData.string(@extended_ascii)
  defp ascii_string(:printable), do: StreamData.string(@extended_ascii_printable)

  defp ascii_codepoint(:all), do: StreamData.integer(0..255)
  defp ascii_codepoint(:printable), do: StreamData.member_of(@extended_ascii_printable)

  defp to_list(c) when is_list(c), do: c
  defp to_list(c) when is_integer(c) or is_atom(c), do: [c]

  defp to_string_and_metadata(delimiters_and_codepoints, options)
       when is_list(delimiters_and_codepoints) do
    # Extract all delimiters from the beginning and end of string
    {starts, no_start} = Enum.split_while(delimiters_and_codepoints, &(&1 in Tokens.delimiters()))
    {ends, no_end} = Enum.reverse(no_start) |> Enum.split_with(&(&1 in Tokens.delimiters()))
    codepoints = Enum.reverse(no_end)

    {to_string(codepoints), Metadata.new(starts ++ ends, options[:regex_opts])}
  end

  defp to_string_and_metadata(single_char, options) when is_integer(single_char) do
    to_string_and_metadata([single_char], options)
  end

  defp split_tokens(tokens) when is_list(tokens) do
    {non_tokens, tokens} =
      Enum.split_with(tokens, fn
        {:non_token, _} -> true
        _ -> false
      end)

    {Enum.map(non_tokens, fn {:non_token, val} -> val end), tokens}
  end

  defp filter_if_zero_width_assertions(gen, non_tokens, regex) do
    # We cannot generate from here based on zero width assertions because
    # the algorithm generates per token, it cannot look ahead or behind and
    # perform a conditional filtering. So instead what we do is, if the regex
    # contains a lookaround, we generate the regex normally, and then do a
    # match filter, because it is expected that the supported zero width assertions
    # are very unlikely to throw non-matching regexes
    supported_zwa = [:negative_lookahead, :negative_lookbehind]

    if Enum.any?(supported_zwa, &(&1 in non_tokens)) do
      StreamData.filter(gen, fn str -> Regex.match?(regex, str) end)
    else
      gen
    end
  end

  defp filter_length(gen, nil), do: gen

  defp filter_length(gen, max_length) do
    StreamData.filter(gen, fn string -> String.length(string) <= max_length end)
  end
end
