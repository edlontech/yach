defmodule YachTui.PanelView do
  @moduledoc """
  Draws a core `panel:<name>` widget, which the runtime sends as a map with
  the panel's title, typed fields and last writer (`Yach.Panel.widget_line/1`),
  as one strip line: the title in bold, then `label value` per field joined
  by ` · `, cut to the width with an ellipsis.
  """

  alias ExRatatui.Style
  alias ExRatatui.Text.Line
  alias ExRatatui.Text.Span

  @bold %Style{modifiers: [:bold]}
  @dim %Style{modifiers: [:dim]}
  @status %{
    "ok" => %Style{fg: :green},
    "warn" => %Style{fg: :yellow},
    "fail" => %Style{fg: :red},
    "pending" => @dim
  }
  @bar_cells 4
  @sep " · "

  @doc "The strip line for `panel`, at most `width` columns wide."
  @spec line(map(), pos_integer()) :: Line.t()
  def line(%{title: title, fields: fields}, width) do
    spans =
      fields
      |> Enum.map(&field/1)
      |> Enum.intersperse([Span.new(@sep, style: @dim)])
      |> List.flatten()

    Line.new(fit([Span.new(title, style: @bold), Span.new("  ") | spans], width))
  end

  defp field(%{label: label, value: nil}),
    do: [Span.new(label <> " "), Span.new("-", style: @dim)]

  defp field(%{label: label, type: "status", value: status}),
    do: [Span.new(label <> " "), Span.new(status, style: @status[status])]

  defp field(%{label: label, type: "progress", value: %{"current" => current, "total" => total}}),
    do: [Span.new(label <> " "), Span.new(bar(current, total))]

  defp field(%{label: label, type: "list", value: items}),
    do: [Span.new("#{label} (#{length(items)})")]

  defp field(%{label: label, type: "number", value: n} = field),
    do: [Span.new("#{label} #{n}#{field[:unit]}")]

  defp field(%{label: label, value: text}), do: [Span.new("#{label} #{text}")]

  @doc "A four-cell progress bar followed by `current/total`; empty when `total` is 0."
  @spec bar(non_neg_integer(), non_neg_integer()) :: String.t()
  def bar(current, total) do
    filled = if total == 0, do: 0, else: round(current / total * @bar_cells)

    String.duplicate("▰", filled) <>
      String.duplicate("▱", @bar_cells - filled) <> " #{current}/#{total}"
  end

  # Cuts the spans so the line fits in `width` columns, ending in an ellipsis
  # when anything was dropped.
  defp fit(spans, width) do
    if Enum.sum(Enum.map(spans, &String.length(&1.content))) <= width,
      do: spans,
      else: cut(spans, max(width - 1, 0), [])
  end

  defp cut([], _left, acc), do: Enum.reverse([Span.new("…", style: @dim) | acc])

  defp cut([span | rest], left, acc) do
    length = String.length(span.content)

    if length <= left,
      do: cut(rest, left - length, [span | acc]),
      else: cut([], 0, [%{span | content: String.slice(span.content, 0, left)} | acc])
  end
end
