defmodule MoreStreamData.Exceptions.UnsupportedToken do
  defexception [:token]

  defp name("(?="), do: "positive lookahead"
  defp name("(?<="), do: "positive lookbehind"
  defp name("(?P="), do: "recursive reference"
  defp name("(*" <> _), do: "PCRE verb / newline mode setting"
  defp name("(?" <> _), do: "unsupported group or inline modifier"
  defp name("\\k"), do: "recursive reference"
  defp name("\\g"), do: "recursive reference"
  defp name(<<?\\, d>>) when d in ?1..?9, do: "recursive reference"
  defp name("\\b"), do: "word boundary"
  defp name("\\B"), do: "non-word boundary"
  defp name(<<_low::utf8, ?-, _high::utf8>>), do: "character range in wrong order"
  defp name(<<?\\, _::utf8>>), do: "unknown escaped symbol"
  defp name(_), do: "unsupported token"

  def message(%{token: token} = _exception) do
    "Unsupported token '#{token}' (#{name(token)})"
  end
end
