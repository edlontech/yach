defmodule YachTui.View do
  @moduledoc """
  Turns a `YachTui.Model` into the full frame: transcript, queued prompts,
  plugin widgets, input box, the inline question panel and status line, with
  the picker and other dialogs as popups on top.

  Pure: it reads the model and returns `{widget, rect}` pairs without I/O.
  """

  alias ExRatatui.Layout
  alias ExRatatui.Layout.Rect
  alias ExRatatui.Style
  alias ExRatatui.Widgets.Block
  alias ExRatatui.Widgets.Block.Title
  alias ExRatatui.Widgets.Clear
  alias ExRatatui.Widgets.List
  alias ExRatatui.Widgets.Paragraph
  alias ExRatatui.Widgets.Popup
  alias ExRatatui.Widgets.Textarea
  alias ExRatatui.Widgets.WidgetList
  alias YachTui.Completion
  alias YachTui.Model
  alias YachTui.Question
  alias YachTui.StatusLine
  alias YachTui.Transcript

  @dim %Style{modifiers: [:dim]}
  @selected %Style{modifiers: [:reversed]}

  @spec render(Model.t(), ExRatatui.Frame.t()) :: [{ExRatatui.widget(), Rect.t()}]
  def render(model, frame) do
    area = %Rect{x: 0, y: 0, width: frame.width, height: frame.height}

    if frame.width < 20 or frame.height < 6 do
      [{%Paragraph{text: "terminal too small", wrap: true}, area}]
    else
      rows = Model.rows(model)

      [transcript, queue, widgets, input, questions, status] =
        Layout.split(area, :vertical, [
          {:fill, 1},
          {:length, rows.queue},
          {:length, rows.widgets},
          {:length, rows.input},
          {:length, rows.questions},
          {:length, 1}
        ])

      [
        {transcript(model), transcript},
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
        StatusLine.widgets(StatusLine.fit(StatusLine.items(model), status.width), status) ++
        queue_rows(model, queue) ++
        widget_rows(model, widgets) ++
        completion(model, input) ++
        question_rows(model, questions) ++ picker(model, area) ++ dialog(model, area)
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

  defp question_rows(%Model{dialogs: [%{kind: :select} = request | _]}, area) do
    case Question.widget(request, area.width, area.height) do
      nil -> []
      widget -> [{widget, area}]
    end
  end

  defp question_rows(_model, _area), do: []

  defp dialog(%Model{dialogs: [%{kind: :select} | _]}, _area), do: []

  defp dialog(%Model{dialogs: [request | _]}, area) do
    text =
      case request do
        %{kind: :api_key, input: input} ->
          masked = String.duplicate("•", String.length(input))
          request.prompt <> "\n\n> " <> masked <> "\n\n[enter] save  [esc] cancel"

        %{input: input} ->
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

    block = %Block{
      titles: [
        %Title{content: title},
        %Title{content: hint(picker), position: :bottom, style: @dim}
      ],
      borders: [:all]
    }

    width =
      cond do
        picker.kind in [:mcp, :mcp_tools] -> 85
        picker.kind in [:models, :skills] -> 70
        true -> 60
      end

    [{%Popup{content: content, block: block, percent_width: width}, area}]
  end

  defp hint(%{kind: :mcp}),
    do: "[enter] tools  [space] on/off  [ctrl+r] reconnect  [ctrl+l] auth"

  defp hint(%{kind: :mcp_tools}), do: "[space] toggle  [esc] back"
  defp hint(%{kind: :skills}), do: "[space] on/off  [enter] use  [esc] close"
  defp hint(_picker), do: "[enter] select  [esc] close"

  defp title(%{kind: :sessions}), do: "resume session"
  defp title(%{kind: :messages}), do: "fork from message"
  defp title(%{kind: :models}), do: "select model"

  defp title(%{kind: :skills, all: items}),
    do: "select skill (#{Enum.count(items, &elem(&1, 1).enabled)}/#{length(items)} on)"

  defp title(%{kind: :mcp}), do: "MCP servers"
  defp title(%{kind: :login}), do: "sign in to"
  defp title(%{kind: :logout}), do: "sign out of"

  defp title(%{kind: :mcp_tools, server: server, all: items}),
    do: "#{server} tools (#{Enum.count(items, &elem(&1, 1).enabled)}/#{length(items)} on)"

  defp empty_label(%{query: query}) when query != "", do: "no matches"
  defp empty_label(%{kind: :sessions}), do: "no sessions"
  defp empty_label(%{kind: :messages}), do: "no messages"
  defp empty_label(%{kind: :models}), do: "no models: run /login to add a provider"
  defp empty_label(%{kind: :login}), do: "no providers"
  defp empty_label(%{kind: :logout}), do: "not signed in to any provider"
  defp empty_label(%{kind: :skills}), do: "no skills found"
  defp empty_label(%{kind: :mcp}), do: "no MCP servers declared"
  defp empty_label(%{kind: :mcp_tools}), do: "no tools cached yet: reconnect the server"
end
