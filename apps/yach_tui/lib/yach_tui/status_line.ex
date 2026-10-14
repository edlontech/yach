defmodule YachTui.StatusLine do
  @moduledoc """
  The status line under the input box: core items followed by the plugin
  segments set through `Yach.UI.segment/4`, laid out on one row.

  Left-aligned items run from the left edge and right-aligned ones end at the
  right edge, separated by a dim ` │ `. When the row is too narrow, `fit/2`
  drops whole items, lowest priority first; the activity indicator and the
  notice are pinned and never dropped. Pure: it returns widgets without I/O.
  """

  alias ExRatatui.Layout.Rect
  alias ExRatatui.Style
  alias ExRatatui.Text.Line
  alias ExRatatui.Text.Span
  alias ExRatatui.Widgets.Paragraph
  alias YachTui.Model

  @dim %Style{modifiers: [:dim]}
  @sep " │ "
  @spinner ~w(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)

  @type item :: %{
          text: String.t(),
          style: Style.t(),
          align: :left | :right,
          priority: integer() | :pinned
        }

  @doc "Core items followed by plugin segments sorted by `{source, key}`."
  @spec items(Model.t()) :: [item()]
  def items(model) do
    busy? = model.status != :idle

    core =
      [
        model.model_name && item(model.model_name, %Style{}, 100),
        item(activity(model), if(busy?, do: %Style{fg: :yellow}, else: @dim), :pinned),
        item(String.slice(model.session_id, 0, 8), @dim, 50),
        not model.transcript.reasoning? && item("thinking hidden", @dim, 60),
        model.notice && item(model.notice, %Style{fg: :cyan}, :pinned)
      ]
      |> Enum.filter(& &1)

    plugins =
      for {_key, segment} <- Enum.sort_by(model.segments, &elem(&1, 0)) do
        %{
          text: segment.text,
          style: %Style{fg: segment.color},
          align: segment.align,
          priority: segment.priority
        }
      end

    core ++ plugins
  end

  @doc "Drops the lowest-priority unpinned items, later ones first on a tie, until the rest fit in `width`."
  @spec fit([item()], non_neg_integer()) :: [item()]
  def fit(items, width) do
    droppable = Enum.reject(items, &(&1.priority == :pinned))

    if used(items) <= width or droppable == [] do
      items
    else
      {victim, _index} =
        droppable
        |> Enum.with_index()
        |> Enum.min_by(fn {item, index} -> {item.priority, -index} end)

      items |> List.delete(victim) |> fit(width)
    end
  end

  @doc "One row: left items, padding, then right items, over `rect`."
  @spec widgets([item()], Rect.t()) :: [{ExRatatui.widget(), Rect.t()}]
  def widgets(items, rect) do
    {left, right} = Enum.split_with(items, &(&1.align == :left))
    gap = max(rect.width - side(left) - side(right), 1)
    spans = spans(left) ++ [Span.new(String.duplicate(" ", gap))] ++ spans(right)
    [{%Paragraph{text: [Line.new(spans)]}, rect}]
  end

  defp item(text, style, priority),
    do: %{text: text, style: style, align: :left, priority: priority}

  defp activity(%Model{status: :idle}), do: "idle"

  defp activity(model) do
    glyph = Enum.at(@spinner, rem(model.elapsed, length(@spinner)))

    label =
      case model.status do
        :compacting -> "compacting"
        :running_tools -> "running tools"
        :generating -> "generating"
      end

    "#{glyph} #{label} #{model.elapsed}s"
  end

  defp used(items) do
    {left, right} = Enum.split_with(items, &(&1.align == :left))
    side(left) + side(right) + if(left != [] and right != [], do: 1, else: 0)
  end

  defp side([]), do: 0

  defp side(items),
    do:
      Enum.sum(Enum.map(items, &String.length(&1.text))) +
        String.length(@sep) * (length(items) - 1)

  defp spans(items) do
    items
    |> Enum.map(&Span.new(&1.text, style: &1.style))
    |> Enum.intersperse(Span.new(@sep, style: @dim))
  end
end
