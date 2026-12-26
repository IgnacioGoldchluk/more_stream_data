defmodule MoreStreamData.RegexGen.Tokenizer.Metadata do
  @moduledoc false

  defstruct anchor_start?: false,
            anchor_end?: false,
            line_start?: false,
            line_end?: false,
            end_optional_newline?: false,
            start_boundary: nil,
            end_boundary: nil

  @type boundary :: nil | :word_boundary | :non_word_boundary

  @type t :: %__MODULE__{
          anchor_start?: boolean(),
          anchor_end?: boolean(),
          line_end?: boolean(),
          line_start?: boolean(),
          end_optional_newline?: boolean(),
          start_boundary: boundary(),
          end_boundary: boundary()
        }

  @spec new([atom()], [atom()], Keyword.t()) :: t()
  def new(delimiters, options, extra \\ [])
      when is_list(delimiters) and is_list(options) and is_list(extra) do
    fullmatch? = Keyword.get(extra, :fullmatch?, false) or :fullmatch in options

    if fullmatch? do
      %__MODULE__{
        anchor_start?: true,
        anchor_end?: true,
        line_start?: false,
        line_end?: false,
        end_optional_newline?: false,
        start_boundary: Keyword.get(extra, :start_boundary),
        end_boundary: Keyword.get(extra, :end_boundary)
      }
    else
      strict_end? = anchor_end?(delimiters, options)
      end_opt_nl? = not strict_end? and :string_end_or_newline in delimiters

      %__MODULE__{
        anchor_start?: anchor_start?(delimiters, options),
        anchor_end?: strict_end?,
        line_start?: line_start?(delimiters, options),
        line_end?: not strict_end? and not end_opt_nl? and line_end?(delimiters, options),
        end_optional_newline?: end_opt_nl?,
        start_boundary: Keyword.get(extra, :start_boundary),
        end_boundary: Keyword.get(extra, :end_boundary)
      }
    end
  end

  defp anchor_end?(delimiters, options) do
    :string_end in delimiters or
      (:line_end in delimiters and not Enum.member?(options, :multiline))
  end

  defp line_end?(delimiters, options), do: :line_end in delimiters and :multiline in options

  defp line_start?(delimiters, options), do: :line_start in delimiters and :multiline in options

  defp anchor_start?(delimiters, options) do
    :firstline in options or :string_start in delimiters or
      (:line_start in delimiters and not Enum.member?(options, :multiline))
  end
end
