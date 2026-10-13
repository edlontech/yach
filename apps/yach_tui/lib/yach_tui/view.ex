defmodule YachTui.View do
  @moduledoc """
  Turns a `YachTui.Model` into the full frame: transcript, queued prompts,
  plugin widgets, status line and input box, with the picker and then the
  current dialog as popups on top.

  Pure: it reads the model and returns `{widget, rect}` pairs without I/O.
  """

  alias ExRatatui.Layout
  alias ExRatatui.Layout.Rect
  alias ExRatatui.Style
  alias ExRatatui.Text.Line
  alias ExRatatui.Text.Span
  alias ExRatatui.Widgets.Block
  alias ExRatatui.Widgets.Clear
  alias ExRatatui.Widgets.List
  alias ExRatatui.Widgets.Paragraph
  alias ExRatatui.Widgets.Popup
  alias ExRatatui.Widgets.Textarea
  alias ExRatatui.Widgets.WidgetList
  alias YachTui.Completion
  alias YachTui.Model
  alias YachTui.Transcript

  @dim %Style{modifiers: [:dim]}
  @selected %Style{modifiers: [:reversed]}
  @spinner ~w(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)

  @spec render(Model.t(), ExRatatui.Frame.t()) :: [{ExRatatui.widget(), Rect.t()}]
  def render(model, frame) do
    area = %Rect{x: 0, y: 0, width: frame.width, height: frame.height}

    if frame.width < 20 or frame.height < 6 do
      [{%Paragraph{text: "terminal too small", wrap: true}, area}]
    else
      rows = Model.rows(model)

      [transcript, queue, widgets, status, input] =
        Layout.split(area, :vertical, [
          {:fill, 1},
          {:length, rows.queue},
          {:length, rows.widgets},
          {:length, 1},
          {:length, rows.input}
        ])

      [
        {transcript(model), transcript},
        {status_line(model), status},
        {%Textarea{
           state: model.textarea,
           cursor_style:
             if(model.focus == :input and model.picker == nil and model.dialogs == [],
               do: @selected,
               else: %Style{}
             ),
           wrap_mode: :word_or_glyph,
           block: %Block{title: model.cwd, borders: [:all]}
         }, input}
      ] ++
        queue_rows(model, queue) ++
        widget_rows(model, widgets) ++
        completion(model, input) ++ picker(model, area) ++ dialog(model, area)
    end
  end

  defp completion(
         %Model{focus: :input, completion: %Completion{items: [_ | _] = items} = c},
         input
       ) do
    pad = items |> Enum.map(&String.length(elem(&1, 0))) |> Enum.max()

    lines =
      for {word, description} <- items, do: String.pad_trailing(word, pad + 2) <> description

    width = min(Enum.max(Enum.map(lines, &String.length/1)) + 2, input.width)
    height = min(length(lines) + 2, min(10, input.y))
    rect = %Rect{x: input.x, y: input.y - height, width: width, height: height}

    [
      {%Clear{}, rect},
      {%List{
         items: lines,
         selected: c.selected,
         highlight_style: @selected,
         block: %Block{borders: [:all]}
       }, rect}
    ]
  end

  defp completion(_model, _input), do: []

  defp transcript(%Model{transcript: t, focus: focus}) do
    %WidgetList{
      items: Transcript.items(t),
      selected: t.selected,
      scroll_offset: t.scroll,
      highlight_style: if(focus == :transcript, do: @selected, else: %Style{})
    }
  end

  defp status_line(model) do
    busy? = model.status != :idle

    spans =
      [
        Span.new(model.model_name || ""),
        Span.new("  "),
        Span.new(status_text(model), style: if(busy?, do: %Style{fg: :yellow}, else: @dim)),
        busy? && Span.new("  #{model.elapsed}s"),
        Span.new("  " <> String.slice(model.session_id, 0, 8), style: @dim),
        not model.transcript.reasoning? && Span.new("  thinking hidden", style: @dim),
        model.notice && Span.new("  " <> model.notice, style: %Style{fg: :cyan})
      ]
      |> Enum.filter(& &1)

    %Paragraph{text: [Line.new(spans)]}
  end

  defp status_text(%Model{status: :idle}), do: "idle"

  defp status_text(model) do
    glyph = Enum.at(@spinner, rem(model.elapsed, length(@spinner)))

    label =
      case model.status do
        :compacting -> "compacting"
        :running_tools -> "running tools"
        :generating -> "generating"
      end

    glyph <> " " <> label
  end

  defp queue_rows(model, area) do
    model.queue
    |> Enum.take(area.height)
    |> Enum.with_index()
    |> Enum.map(fn {item, index} ->
      style =
        if model.focus == :queue and index == model.queue_selected, do: @selected, else: @dim

      first_line = item.text |> String.split("\n", parts: 2) |> hd()

      {%Paragraph{text: "queued: " <> first_line, style: style},
       %Rect{x: area.x, y: area.y + index, width: area.width, height: 1}}
    end)
  end

  defp widget_rows(model, area),
    do: [{%Paragraph{text: model |> Model.widget_lines() |> Enum.join("\n")}, area}]

  defp dialog(%Model{dialogs: [request | _]}, area) do
    text =
      case request do
        %{kind: :input, input: input} ->
          request.prompt <> "\n\n> " <> input <> "\n\n[enter] submit  [esc] cancel"

        _confirm ->
          request.prompt <> "\n\n[y] yes  [n] no  [esc] cancel"
      end

    block = %Block{title: request.source, borders: [:all]}
    [{%Popup{content: %Paragraph{text: text, wrap: true}, block: block}, area}]
  end

  defp dialog(_model, _area), do: []

  defp picker(%Model{picker: nil}, _area), do: []

  defp picker(%Model{picker: picker}, area) do
    content =
      case picker.items do
        [] ->
          %Paragraph{text: empty_label(picker)}

        items ->
          %List{
            items: Enum.map(items, &elem(&1, 0)),
            selected: picker.selected,
            highlight_style: @selected
          }
      end

    title = if picker.query == "", do: title(picker), else: "#{title(picker)}: #{picker.query}"
    [{%Popup{content: content, block: %Block{title: title, borders: [:all]}}, area}]
  end

  defp title(%{kind: :sessions}), do: "resume session"
  defp title(%{kind: :messages}), do: "fork from message"
  defp title(%{kind: :models}), do: "select model"
  defp title(%{kind: :skills}), do: "select skill"
  defp title(%{kind: :mcp}), do: "MCP servers"

  defp empty_label(%{query: query}) when query != "", do: "no matches"
  defp empty_label(%{kind: :sessions}), do: "no sessions"
  defp empty_label(%{kind: :messages}), do: "no messages"
  defp empty_label(%{kind: :models}), do: "no models: configure a provider API key"
  defp empty_label(%{kind: :skills}), do: "no skills found"
  defp empty_label(%{kind: :mcp}), do: "no MCP servers declared"
end
