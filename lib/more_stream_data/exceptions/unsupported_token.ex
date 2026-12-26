defmodule MoreStreamData.Exceptions.UnsupportedToken do
  defexception [:token]

  defp name("(?P=" <> _), do: "recursive or forward reference"
  defp name("(*" <> _), do: "PCRE verb / newline mode setting"
  defp name("(?" <> _), do: "unsupported group or inline modifier"
  defp name("\\k" <> _), do: "recursive or forward reference"
  defp name("\\g" <> _), do: "recursive or forward reference"
  defp name("\\p" <> _), do: "unknown Unicode property"
  defp name("\\P" <> _), do: "unknown Unicode property"
  defp name(<<?\\, d>>) when d in ?1..?9, do: "recursive or forward reference"
  defp name(<<_low::utf8, ?-, _high::utf8>>), do: "character range in wrong order"
  defp name(<<?\\, _::utf8>>), do: "unknown escaped symbol"
  defp name(_), do: "unsupported token"

  def message(%{token: token} = _exception) do
    "Unsupported token '#{token}' (#{name(token)})"
  end
end
