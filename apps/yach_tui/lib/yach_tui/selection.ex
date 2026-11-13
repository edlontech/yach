defmodule YachTui.Selection do
  @moduledoc """
  A mouse drag or vim visual selection over the transcript, in screen cells.

  `anchor` is where the left button went down and `cursor` where it is now,
  both kept inside `area`, the transcript rows without the scrollbar column.
  Like a terminal selection it runs in reading order: from the earlier cell to
  the end of its row, through every full row between, to the later cell.
  Pure: the text comes from a screen dump the caller renders.
  """

  alias ExRatatui.Layout.Rect

  @enforce_keys [:anchor, :cursor, :area]
  defstruct [:anchor, :cursor, :area]

  @type point :: {non_neg_integer(), non_neg_integer()}
  @type t :: %__MODULE__{anchor: point(), cursor: point(), area: Rect.t()}

  @doc "Starts a selection at `{x, y}` inside `area`."
  @spec new(Rect.t(), non_neg_integer(), non_neg_integer()) :: t()
  def new(%Rect{} = area, x, y) do
    point = clamp(area, x, y)
    %__MODULE__{anchor: point, cursor: point, area: area}
  end

  @doc "Moves the cursor to `{x, y}`, clamped to the area."
  @spec extend(t(), integer(), integer()) :: t()
  def extend(%__MODULE__{} = s, x, y), do: %{s | cursor: clamp(s.area, x, y)}

  @doc "Moves the cursor one cell, or to an edge of the area, as vim's visual mode does."
  @spec move(t(), :left | :right | :up | :down | :home | :end | :top | :bottom) :: t()
  def move(%__MODULE__{cursor: {x, y}, area: a} = s, motion) do
    case motion do
      :left -> extend(s, x - 1, y)
      :right -> extend(s, x + 1, y)
      :up -> extend(s, x, y - 1)
      :down -> extend(s, x, y + 1)
      :home -> extend(s, a.x, y)
      :end -> extend(s, a.x + a.width - 1, y)
      :top -> extend(s, x, a.y)
      :bottom -> extend(s, x, a.y + a.height - 1)
    end
  end

  @doc "The same rows, each taken whole: vim's linewise visual mode."
  @spec lines(t()) :: t()
  def lines(%__MODULE__{anchor: {_ax, ay}, cursor: {_cx, cy}, area: a} = s),
    do: %{s | anchor: {a.x, min(ay, cy)}, cursor: {a.x + a.width - 1, max(ay, cy)}}

  @doc "Whether the selection covers no cell yet: a click without a drag."
  @spec empty?(t()) :: boolean()
  def empty?(%__MODULE__{anchor: anchor, cursor: cursor}), do: anchor == cursor

  @doc "One single-row rect per selected row, for highlighting."
  @spec rects(t()) :: [Rect.t()]
  def rects(%__MODULE__{} = s) do
    if empty?(s),
      do: [],
      else:
        for({y, from, to} <- spans(s), do: %Rect{x: from, y: y, width: to - from + 1, height: 1})
  end

  @doc """
  The selected text of `screen`, the frame as newline-separated rows. Each
  row loses its trailing blanks, and rows starting at the area's left edge
  lose the indent they share, so copied code keeps only its own indentation.
  """
  @spec text(t(), String.t()) :: String.t()
  def text(%__MODULE__{} = s, screen) do
    rows = String.split(screen, "\n")

    lines =
      for {y, from, to} <- spans(s) do
        rows
        |> Enum.at(y, "")
        |> String.graphemes()
        |> Enum.slice(from..to//1)
        |> Enum.join()
        |> String.trim_trailing()
      end

    {{x, _y}, _end} = ordered(s)

    case x > s.area.x do
      true -> [hd(lines) | dedent(tl(lines))]
      false -> dedent(lines)
    end
    |> Enum.join("\n")
  end

  defp spans(s) do
    {{sx, sy}, {ex, ey}} = ordered(s)
    right = s.area.x + s.area.width - 1

    for y <- sy..ey//1,
        do: {y, if(y == sy, do: sx, else: s.area.x), if(y == ey, do: ex, else: right)}
  end

  defp ordered(%__MODULE__{anchor: {ax, ay} = a, cursor: {cx, cy} = c}),
    do: if({ay, ax} <= {cy, cx}, do: {a, c}, else: {c, a})

  defp dedent(lines) do
    indent =
      lines
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&(String.length(&1) - String.length(String.trim_leading(&1, " "))))
      |> Enum.min(fn -> 0 end)

    Enum.map(lines, &String.slice(&1, indent..-1//1))
  end

  defp clamp(%Rect{} = r, x, y) do
    {x |> max(r.x) |> min(r.x + r.width - 1), y |> max(r.y) |> min(r.y + r.height - 1)}
  end
end
