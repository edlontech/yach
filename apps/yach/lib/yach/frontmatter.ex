defmodule Yach.Frontmatter do
  @moduledoc "Splits Markdown YAML frontmatter from its unmodified body."

  @doc "Returns a YAML map and body, or `:error` for missing or invalid frontmatter."
  @spec parse(String.t()) :: {:ok, map(), String.t()} | :error
  def parse("---\n" <> rest), do: parse_fenced(rest)
  def parse("---\r\n" <> rest), do: parse_fenced(rest)
  def parse(_), do: :error

  defp parse_fenced(rest) do
    with [yaml, body] <- String.split(rest, ~r/\r?\n---\r?\n/, parts: 2),
         {:ok, metadata} when is_map(metadata) <- YamlElixir.read_from_string(yaml) do
      {:ok, metadata, body}
    else
      _ -> :error
    end
  end
end
