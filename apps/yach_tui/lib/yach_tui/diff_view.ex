defmodule YachTui.DiffView do
  @moduledoc """
  Draws the working-copy diff, the `files` of a `Yach.VCS` snapshot, as a
  bordered block titled with the file count and the added and removed totals.

  Every file is a header row (`path +added -removed`) followed by its diff
  lines: additions green, removals red, hunk headers cyan. Files are separated
  by a blank row, and a file whose lines the runtime capped ends with a
  `… diff truncated` row. Rows are not wrapped; the terminal cuts long ones.
  """

  alias ExRatatui.Layout.Rect
  alias ExRatatui.Style
  alias ExRatatui.Text.Line
  alias ExRatatui.Text.Span
  alias ExRatatui.Widgets.Block
  alias ExRatatui.Widgets.Block.Title
  alias ExRatatui.Widgets.Paragraph

  @bold %Style{modifiers: [:bold]}
  @dim %Style{modifiers: [:dim]}
  @added %Style{fg: :green}
  @removed %Style{fg: :red}
  @hunk %Style{fg: :cyan}

  @doc "Rows the diff of `files` takes, before scrolling."
  @spec height([Yach.VCS.file()]) :: non_neg_integer()
  def height(files), do: length(rows(files))

  @doc "Every row of the diff, styled, with file paths cut to fit `width` columns."
  @spec lines([Yach.VCS.file()], non_neg_integer()) :: [Line.t()]
  def lines(files, width), do: files |> rows() |> Enum.map(&line(&1, width))

  @doc """
  The block drawn in `area`, showing the rows from `scroll` on. A `scroll`
  past the last full page shows the last page. The border is highlighted
  while the panel has focus.
  """
  @spec widgets([Yach.VCS.file()], non_neg_integer(), Rect.t(), boolean()) ::
          [{ExRatatui.widget(), Rect.t()}]
  def widgets(files, scroll, %Rect{} = area, focused?) do
    rows = rows(files)
    inner = max(area.height - 2, 0)
    scroll = min(scroll, max(length(rows) - inner, 0))

    block = %Block{
      borders: [:all],
      border_type: :rounded,
      border_style: if(focused?, do: @hunk, else: @dim),
      titles: [%Title{content: Line.new(title(files))} | position(scroll, inner, length(rows))]
    }

    text = rows |> Enum.slice(scroll, inner) |> Enum.map(&line(&1, max(area.width - 2, 0)))
    [{%Paragraph{text: text, block: block}, area}]
  end

  defp title(files) do
    [
      Span.new(" changes ", style: @bold),
      Span.new("· #{count(length(files))} ", style: @dim),
      Span.new("+#{sum(files, :added)}", style: @added),
      Span.new(" "),
      Span.new("-#{sum(files, :removed)} ", style: @removed)
    ]
  end

  defp count(1), do: "1 file"
  defp count(n), do: "#{n} files"

  defp sum(files, key), do: files |> Enum.map(& &1[key]) |> Enum.sum()

  defp position(_scroll, inner, total) when total <= inner, do: []

  defp position(scroll, inner, total) do
    text = " #{scroll + 1}-#{scroll + inner}/#{total} "
    [%Title{content: text, position: :bottom, alignment: :right, style: @dim}]
  end

  defp rows(files) do
    files
    |> Enum.map(fn file -> [{:file, file} | file.lines] ++ cut(file) end)
    |> Enum.intersperse([""])
    |> Enum.concat()
  end

  # The counts cover the whole change, so fewer changed lines than counted
  # means the runtime dropped some.
  defp cut(%{lines: []}), do: []

  defp cut(file) do
    shown =
      Enum.count(file.lines, &(String.starts_with?(&1, "+") or String.starts_with?(&1, "-")))

    if shown < file.added + file.removed, do: [:cut], else: []
  end

  defp line({:file, file}, width) do
    counts = " +#{file.added} -#{file.removed}"

    Line.new([
      Span.new(fit(file.path, width - String.length(counts)), style: @bold),
      Span.new(" "),
      Span.new("+#{file.added}", style: @added),
      Span.new(" "),
      Span.new("-#{file.removed}", style: @removed)
    ])
  end

  defp line(:cut, _width), do: Line.new([Span.new("… diff truncated", style: @dim)])
  defp line("", _width), do: Line.new([])

  defp line(text, _width),
    do: Line.new([Span.new(String.replace(text, "\t", "    "), style: style(text))])

  defp style("+" <> _rest), do: @added
  defp style("-" <> _rest), do: @removed
  defp style("@@" <> _rest), do: @hunk
  defp style("\\" <> _rest), do: @dim
  defp style(_context), do: %Style{}

  # The end of a path names the file, so a path too long loses its start.
  defp fit(path, width) do
    if String.length(path) <= width,
      do: path,
      else: "…" <> String.slice(path, -max(width - 1, 0), max(width - 1, 0))
  end
end
