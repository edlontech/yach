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
  alias YachTui.Usage

  @dim %Style{modifiers: [:dim]}
  @sep " │ "
  @spinner ~w(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)

  @type item :: %{
          text: String.t(),
          style: Style.t(),
          align: :left | :right,
          priority: integer() | :pinned
        }

  @doc """
  Core items followed by plugin segments sorted by `{source, key}`. Plan
  limits (5-hour and weekly) and session usage (context, cost, cache hit
  rate) are right-aligned and shown once known.
  While a teammate is viewed, a `root › <handle>` breadcrumb leads the row,
  after the vim mode when `tui.vim_mode` is on.
  """
  @spec items(Model.t()) :: [item()]
  def items(model) do
    busy? = model.status != :idle

    core =
      [
        vim(model.vim),
        breadcrumb(model),
        model.model_name && item(model.model_name, %Style{}, 100),
        item(activity(model), if(busy?, do: %Style{fg: :yellow}, else: @dim), :pinned),
        item(String.slice(model.session_id, 0, 8), @dim, 50),
        not model.transcript.reasoning? && item("thinking hidden", @dim, 60),
        model.notice && item(model.notice, %Style{fg: :cyan}, :pinned),
        item(to_string(model.permission_mode), mode_style(model.permission_mode), 90),
        model.reasoning_effort && item("effort #{model.reasoning_effort}", @dim, 85),
        limits(model.usage.limits),
        context(model.usage),
        cost(model.usage.cost),
        cache(model.usage)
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

  defp item(text, style, priority, align \\ :left),
    do: %{text: text, style: style, align: align, priority: priority}

  defp breadcrumb(%Model{handle: handle, session_id: id, root_id: root})
       when is_binary(handle) and id != root,
       do: item("root › #{handle}", %Style{fg: :magenta}, 110)

  defp breadcrumb(_model), do: nil

  defp vim(nil), do: nil
  defp vim(:insert), do: item("INSERT", %Style{fg: :green}, 105)
  defp vim(:normal), do: item("NORMAL", %Style{fg: :cyan}, 105)
  defp vim(:visual), do: item("VISUAL", %Style{fg: :magenta}, 105)
  defp vim(:visual_line), do: item("V-LINE", %Style{fg: :magenta}, 105)

  defp mode_style(:ask), do: @dim
  defp mode_style(:auto), do: %Style{fg: :yellow}
  defp mode_style(:yolo), do: %Style{fg: :red}

  defp context(%Usage{context: nil}), do: nil

  defp context(%Usage{context: tokens, window: nil}),
    do: item("ctx #{k(tokens)}", %Style{}, 90, :right)

  defp context(%Usage{context: tokens, window: window} = usage) do
    percent = Usage.context_percent(usage)
    style = if percent >= 80, do: %Style{fg: :yellow}, else: %Style{}
    item("ctx #{k(tokens)}/#{k(window)} #{percent}%", style, 90, :right)
  end

  defp limits(limits) when map_size(limits) > 0 do
    text =
      [{"5h", "5h"}, {"7d", "wk"}]
      |> Enum.filter(fn {key, _label} -> Map.has_key?(limits, key) end)
      |> Enum.map_join(" · ", fn {key, label} -> "#{label} #{limits[key]}%" end)

    style = if Enum.any?(Map.values(limits), &(&1 >= 80)), do: %Style{fg: :yellow}, else: %Style{}
    item(text, style, 75, :right)
  end

  defp limits(_limits), do: nil

  defp cost(nil), do: nil

  defp cost(cost) do
    decimals = if cost < 1, do: 4, else: 2
    item("$" <> :erlang.float_to_binary(cost / 1, decimals: decimals), %Style{}, 80, :right)
  end

  defp cache(usage) do
    case Usage.cache_hit_rate(usage) do
      nil -> nil
      rate -> item("cache #{rate}%", %Style{}, 70, :right)
    end
  end

  defp k(tokens) when tokens < 1000, do: Integer.to_string(tokens)
  defp k(tokens), do: "#{round(tokens / 1000)}k"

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
