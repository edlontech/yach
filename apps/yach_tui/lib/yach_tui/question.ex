defmodule YachTui.Question do
  @moduledoc """
  Draws a `:select` request as a panel right below the input box instead of a
  popup: the prompt, one row per option with its description, the free-text
  row and the key hints on the block's bottom border.

  `YachTui.Model.rows/1` reserves exactly the rows `height/3` asks for, so the
  transcript gives up rows instead of the panel being clipped. Lines are
  wrapped here rather than by the paragraph widget, and when the reserved
  space is smaller than the content the paragraph scrolls to keep the
  highlighted row visible.
  """

  alias ExRatatui.Style
  alias ExRatatui.Text
  alias ExRatatui.Text.Line
  alias ExRatatui.Text.Span
  alias ExRatatui.Widgets.Block
  alias ExRatatui.Widgets.Block.Title
  alias ExRatatui.Widgets.Paragraph

  @dim %Style{modifiers: [:dim]}
  @bold %Style{modifiers: [:bold]}
  @selected %Style{modifiers: [:reversed]}

  @doc """
  Rows the panel needs at `width`, borders included, capped at `budget` but
  never below the three rows a bordered panel takes.
  """
  @spec height(map(), pos_integer(), non_neg_integer()) :: non_neg_integer()
  def height(request, width, budget) do
    {lines, _anchor} = content(request, width)
    min(length(lines) + 2, max(budget, 3))
  end

  @doc "The panel for `request`, or `nil` when `height` leaves no room for content."
  @spec widget(map(), pos_integer(), non_neg_integer()) :: Paragraph.t() | nil
  def widget(request, width, height) when height >= 3 do
    {lines, anchor} = content(request, width)
    visible = height - 2

    %Paragraph{
      text: Text.new(lines),
      scroll: {scroll(length(lines), anchor, visible), 0},
      block: block(request)
    }
  end

  def widget(_request, _width, _height), do: nil

  defp block(request) do
    %Block{
      titles: [
        %Title{content: request.source, style: @dim},
        %Title{content: hint(request), position: :bottom, style: @dim}
      ],
      borders: [:all]
    }
  end

  defp hint(%{multi: true}), do: "[up/down] choose  [space] toggle  [enter] submit  [esc] cancel"
  defp hint(_request), do: "[up/down] choose  [enter] submit  [esc] cancel"

  # The prompt, a blank row, one block of rows per option and the free-text row.
  defp content(request, width) do
    inner = max(width - 4, 1)

    prompt =
      for line <- wrap(request.prompt, inner),
          do: Line.new([Span.new(" " <> line, style: @bold)])

    {options, anchor} = option_rows(request, inner)
    {prompt ++ [Line.new([])] ++ options, length(prompt) + 1 + anchor}
  end

  defp option_rows(request, width) do
    {rows, anchor} =
      request.options
      |> Enum.with_index()
      |> Enum.reduce({[], nil}, fn {option, index}, {rows, anchor} ->
        anchor = if anchor == nil and index == request.selected, do: length(rows), else: anchor
        {rows ++ option_lines(request, option, index, width), anchor}
      end)

    anchor =
      cond do
        anchor != nil -> anchor
        request.selected == length(request.options) -> length(rows)
        true -> 0
      end

    {rows ++ [free_row(request)], anchor}
  end

  defp option_lines(request, option, index, width) do
    selected? = index == request.selected
    head = head(request, index)
    text_width = max(width - String.length(head), 1)

    label =
      option.label
      |> wrap(text_width)
      |> Enum.with_index()
      |> Enum.map(fn {line, position} ->
        prefix = if position == 0, do: head, else: pad(String.length(head))
        Line.new([Span.new(" " <> prefix <> line, style: style(selected?))])
      end)

    description =
      for line <- wrap(option.description || "", text_width), line != "" do
        Line.new([
          Span.new(" " <> pad(String.length(head)) <> line,
            style: if(selected?, do: @bold, else: @dim)
          )
        ])
      end

    label ++ description
  end

  defp head(request, index) do
    cursor = if index == request.selected, do: "> ", else: "  "

    marker =
      cond do
        not Map.get(request, :multi, false) -> ""
        MapSet.member?(request.checked, index) -> "[x] "
        true -> "[ ] "
      end

    cursor <> marker
  end

  defp free_row(request) do
    input? = Map.has_key?(request, :input)
    selected? = not input? and request.selected == length(request.options)
    cursor = if input? or selected?, do: "> ", else: "  "
    text = if input?, do: request.input <> "▏", else: "Type your own answer"

    Line.new([Span.new(" " <> cursor <> text, style: style(selected?))])
  end

  defp style(true), do: @selected
  defp style(false), do: %Style{}

  defp pad(n), do: String.duplicate(" ", max(n, 0))

  defp scroll(total, anchor, visible) do
    max(0, min(anchor - visible + 1, total - visible))
  end

  # Words are packed greedily; widths use `String.length`, the same
  # approximation `YachTui.Picker` uses for its padding. A word wider than
  # `width` is cut into chunks of `width`, so long JSON stays readable.
  defp wrap(text, width) do
    text
    |> String.split("\n")
    |> Enum.flat_map(fn line ->
      line
      |> String.split(" ", trim: true)
      |> Enum.flat_map(&chunk(&1, width))
      |> pack(width, [])
    end)
    |> case do
      [] -> [""]
      lines -> lines
    end
  end

  defp chunk(word, width),
    do: word |> String.graphemes() |> Enum.chunk_every(width) |> Enum.map(&Enum.join/1)

  defp pack([], _width, acc), do: Enum.reverse(acc)
  defp pack([word | rest], width, []), do: pack(rest, width, [word])

  defp pack([word | rest], width, [current | done]) do
    if String.length(current) + String.length(word) + 1 <= width,
      do: pack(rest, width, [current <> " " <> word | done]),
      else: pack(rest, width, [word, current | done])
  end
end
