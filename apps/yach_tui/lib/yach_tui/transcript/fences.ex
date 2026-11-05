defmodule YachTui.Transcript.Fences do
  @moduledoc """
  Splits markdown into prose and fenced code blocks, so code renders through
  a syntax-highlighting widget instead of the markdown one.

  Fences follow CommonMark at the top level: a line of three or more backticks
  or tildes, indented at most three spaces, opens a block, and the first word
  of its info string is the language. A line of the same character, at least
  as long and with nothing after it, closes the block. An unclosed fence runs
  to the end of the text, so a block still streaming renders as code. Fences
  nested deeper, such as inside list items, stay in the prose.
  """

  @type segment :: {:prose, String.t()} | {:code, String.t() | nil, String.t()}

  @backtick ~r/^ {0,3}(`{3,})([^`]*)$/
  @tilde ~r/^ {0,3}(~{3,})(.*)$/
  @close ~r/^ {0,3}(`{3,}|~{3,})\s*$/

  @doc """
  Splits `text` into segments in order. Whitespace-only prose between blocks
  is dropped; text without any content yields a single prose segment.
  """
  @spec split(String.t()) :: [segment()]
  def split(text) do
    {acc, open} = text |> String.split("\n") |> Enum.reduce({[], {:prose, []}}, &line/2)

    case Enum.reverse(push(acc, open)) do
      [] -> [{:prose, text}]
      segments -> segments
    end
  end

  defp line(line, {acc, {:prose, lines} = prose}) do
    case open(line) do
      {fence, language} -> {push(acc, prose), {:code, fence, language, []}}
      nil -> {acc, {:prose, [line | lines]}}
    end
  end

  defp line(line, {acc, {:code, fence, language, lines} = code}) do
    if closes?(line, fence),
      do: {push(acc, code), {:prose, []}},
      else: {acc, {:code, fence, language, [line | lines]}}
  end

  defp open(line) do
    case Regex.run(@backtick, line) || Regex.run(@tilde, line) do
      [_, fence, info] -> {fence, info |> String.split() |> List.first()}
      nil -> nil
    end
  end

  defp closes?(line, fence) do
    case Regex.run(@close, line) do
      [_, close] ->
        String.first(close) == String.first(fence) and
          String.length(close) >= String.length(fence)

      nil ->
        false
    end
  end

  defp push(acc, {:prose, lines}) do
    prose = lines |> Enum.reverse() |> Enum.join("\n")
    if String.trim(prose) == "", do: acc, else: [{:prose, prose} | acc]
  end

  defp push(acc, {:code, _fence, language, lines}),
    do: [{:code, language, lines |> Enum.reverse() |> Enum.join("\n")} | acc]
end
