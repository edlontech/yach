defmodule YachTui.TodoView do
  @moduledoc """
  Styles the lines of the core `todo` widget, which `Yach.Todo.widget_lines/1`
  sends as plain text: a `tasks <done>/<total> done` header, `\u25B8` for the task
  in progress, `\u25CB` for pending tasks and `\u2713` for completed ones.

  The runtime stays terminal-agnostic, so every other widget line is drawn as
  plain text and only the glyphs above carry a style here.
  """

  alias ExRatatui.Style
  alias ExRatatui.Text.Line
  alias ExRatatui.Text.Span

  @dim %Style{modifiers: [:dim]}
  @bold %Style{modifiers: [:bold]}
  @complete %Style{fg: :green, modifiers: [:bold]}
  @active %Style{fg: :cyan, modifiers: [:bold]}
  @finished %Style{fg: :green}

  @doc "One styled line for a plain `todo` widget line."
  @spec line(String.t()) :: Line.t()
  def line("tasks " <> rest = text) do
    case String.split(rest, " ") do
      [count, "done"] ->
        Line.new([
          Span.new("tasks ", style: @dim),
          Span.new(count, style: count_style(count)),
          Span.new(" done", style: @dim)
        ])

      _parts ->
        Line.new([Span.new(text, style: @dim)])
    end
  end

  def line("\u25B8" <> rest),
    do: Line.new([Span.new("\u25B8", style: @active), Span.new(rest, style: @active)])

  def line("\u25CB" <> rest),
    do: Line.new([Span.new("\u25CB", style: @dim), Span.new(rest)])

  def line("\u2713" <> rest),
    do: Line.new([Span.new("\u2713", style: @finished), Span.new(rest, style: @finished)])

  def line(text), do: Line.new([Span.new(text)])

  defp count_style(count) do
    case String.split(count, "/") do
      [done, done] -> @complete
      _parts -> @bold
    end
  end
end
