defmodule YachTui.PanelView do
  @moduledoc """
  Draws a core `panel:<name>` widget, which the runtime sends as a map with
  the panel's title, typed fields, last writer and source status
  (`Yach.Panel.widget_line/1`), as a bordered block with the last writer and
  any source status in its title.

  Inline fields (text, number, status, progress, list, and any unset field)
  share the first row as `label value` joined by ` · `, cut to the width with
  an ellipsis. Each set gauge, sparkline, bar chart and table gets rows of its
  own: its label in a left column and the ratatui widget beside it.
  """

  alias ExRatatui.Layout.Rect
  alias ExRatatui.Style
  alias ExRatatui.Text.Line
  alias ExRatatui.Text.Span
  alias ExRatatui.Widgets.Bar
  alias ExRatatui.Widgets.BarChart
  alias ExRatatui.Widgets.Block
  alias ExRatatui.Widgets.Block.Title
  alias ExRatatui.Widgets.LineGauge
  alias ExRatatui.Widgets.Paragraph
  alias ExRatatui.Widgets.Sparkline
  alias ExRatatui.Widgets.Table

  @bold %Style{modifiers: [:bold]}
  @dim %Style{modifiers: [:dim]}
  @accent %Style{fg: :cyan}
  @status %{
    "ok" => %Style{fg: :green},
    "warn" => %Style{fg: :yellow},
    "fail" => %Style{fg: :red},
    "pending" => @dim
  }
  @charts ~w(gauge sparkline bar_chart table)
  @max_label 16
  @bar_cells 4
  @sep " · "

  @doc "Rows the panel's block takes: its borders, the inline row and every chart's rows."
  @spec height(map()) :: pos_integer()
  def height(panel), do: 2 + (panel |> rows() |> Enum.map(&elem(&1, 1)) |> Enum.sum())

  @doc """
  The block and its contents drawn in `area`; rows that do not fit in a
  shorter area are cut from the bottom.
  """
  @spec widgets(map(), Rect.t()) :: [{ExRatatui.widget(), Rect.t()}]
  def widgets(%{title: title} = panel, %Rect{} = area) do
    block = %Block{
      borders: [:all],
      border_type: :rounded,
      border_style: @dim,
      titles: [
        %Title{content: Span.new(" #{title} ", style: @bold)}
        | source_title(panel) ++ writer(panel)
      ]
    }

    inner = %Rect{
      x: area.x + 1,
      y: area.y + 1,
      width: max(area.width - 2, 0),
      height: max(area.height - 2, 0)
    }

    bottom = inner.y + inner.height
    label = label_width(panel, inner.width)

    {rows, _y} =
      Enum.flat_map_reduce(rows(panel), inner.y, fn {row, height}, y ->
        case min(height, bottom - y) do
          height when height > 0 ->
            {row(row, %Rect{inner | y: y, height: height}, label), y + height}

          _none ->
            {[], y}
        end
      end)

    [{block, area} | rows]
  end

  @doc "The inline row for `fields`, at most `width` columns wide."
  @spec line([map()], non_neg_integer()) :: Line.t()
  def line(fields, width) do
    fields
    |> Enum.map(&field/1)
    |> Enum.intersperse([Span.new(@sep, style: @dim)])
    |> List.flatten()
    |> fit(width)
    |> Line.new()
  end

  @doc "A four-cell progress bar followed by `current/total`; empty when `total` is 0."
  @spec bar(non_neg_integer(), non_neg_integer()) :: String.t()
  def bar(current, total) do
    filled = if total == 0, do: 0, else: round(current / total * @bar_cells)

    String.duplicate("▰", filled) <>
      String.duplicate("▱", @bar_cells - filled) <> " #{current}/#{total}"
  end

  defp source_title(%{source_status: status}) when is_binary(status) do
    style = if String.starts_with?(status, "error: "), do: @status["fail"], else: @dim
    status = String.replace(status, ["\r\n", "\r", "\n"], " ")
    [%Title{content: " #{status} ", style: style}]
  end

  defp source_title(_panel), do: []

  defp writer(%{updated_by: by}) when is_binary(by),
    do: [%Title{content: " #{by} ", alignment: :right, style: @dim}]

  defp writer(_panel), do: []

  # `{row, height}` pairs: the inline fields first (always present unless
  # every field is a set chart), then one entry per set chart.
  defp rows(%{fields: fields}) do
    {charts, inline} = Enum.split_with(fields, &chart?/1)
    charts = Enum.map(charts, &{&1, chart_height(&1)})
    if inline == [] and charts != [], do: charts, else: [{{:inline, inline}, 1} | charts]
  end

  defp chart?(%{type: type, value: value}), do: type in @charts and value != nil

  defp chart_height(%{type: "table", value: rows}), do: 1 + length(rows)
  defp chart_height(%{type: "bar_chart", value: bars}), do: max(length(bars), 1)
  defp chart_height(_field), do: 1

  defp label_width(%{fields: fields}, width) do
    longest =
      for(field <- fields, chart?(field), do: String.length(field.label))
      |> Enum.max(fn -> 0 end)

    Enum.min([longest + 1, @max_label, div(width, 3)])
  end

  defp row({:inline, fields}, rect, _label),
    do: [{%Paragraph{text: [line(fields, rect.width)]}, rect}]

  defp row(field, %Rect{} = rect, label) do
    area = %Rect{rect | x: rect.x + label, width: rect.width - label}

    [
      {%Paragraph{text: field.label}, %Rect{rect | width: label, height: 1}},
      {chart(field, area), area}
    ]
  end

  defp chart(%{type: "gauge", value: percent}, _area),
    do: %LineGauge{
      ratio: percent / 100,
      label: "#{percent}%",
      filled_style: @accent,
      unfilled_style: @dim
    }

  # Only the newest points that fit, so the latest one is always shown.
  defp chart(%{type: "sparkline", value: points}, area),
    do: %Sparkline{data: Enum.take(points, -area.width), style: @accent}

  defp chart(%{type: "bar_chart", value: bars}, _area),
    do: %BarChart{
      data: Enum.map(bars, &%Bar{label: &1["label"], value: &1["value"]}),
      direction: :horizontal,
      bar_gap: 0,
      bar_style: @accent
    }

  defp chart(%{type: "table", value: rows, columns: columns}, _area),
    do: %Table{
      header: columns,
      rows: rows,
      widths: Enum.map(columns, fn _column -> {:fill, 1} end),
      header_style: @bold
    }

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
