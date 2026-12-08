defmodule YachTui.View do
  @moduledoc """
  Turns a `YachTui.Model` into the full frame: transcript with the diff panel
  docked on one of its sides, queued prompts, plugin widgets, input box, the
  inline question panel and status line, with the picker and other dialogs as
  popups on top. While the `/agents-view` grid is open it replaces everything
  above the question panel and status line.

  Pure: it reads the model and returns `{widget, rect}` pairs without I/O.
  """

  alias ExRatatui.Layout
  alias ExRatatui.Layout.Rect
  alias ExRatatui.Style
  alias ExRatatui.Text.Line
  alias ExRatatui.Text.Span
  alias ExRatatui.Widgets.Block
  alias ExRatatui.Widgets.Block.Title
  alias ExRatatui.Widgets.Clear
  alias ExRatatui.Widgets.List
  alias ExRatatui.Widgets.Paragraph
  alias ExRatatui.Widgets.Popup
  alias ExRatatui.Widgets.Scrollbar
  alias ExRatatui.Widgets.Table
  alias ExRatatui.Widgets.Textarea
  alias Yach.Tools.Jobs
  alias YachTui.AgentsView
  alias YachTui.Completion
  alias YachTui.DiffView
  alias YachTui.Model
  alias YachTui.PanelView
  alias YachTui.Pastes
  alias YachTui.Picker
  alias YachTui.Question
  alias YachTui.Selection
  alias YachTui.StatusLine
  alias YachTui.TodoView
  alias YachTui.Transcript
  alias YachTui.UsageView

  @dim %Style{modifiers: [:dim]}
  @selected %Style{modifiers: [:reversed]}
  @cursor %Style{fg: :black, bg: :magenta}
  @paste %Style{fg: :cyan}
  @usage_tabs [day: "Day", model: "Model", project: "Project"]
  @usage_periods %{today: "today", week: "7d", month: "30d", all: "all"}
  # Fixed usage columns (tokens, bar, cost, requests) plus spacing and borders.
  @usage_fixed 6 + 10 + 22 + 5 + 4 + 2

  @doc """
  Returns the widgets and rects that make up one frame of `model`.

  Popups are appended last so they draw on top of the main layout.
  """
  @spec render(Model.t(), ExRatatui.Frame.t()) :: [{ExRatatui.widget(), Rect.t()}]
  def render(model, frame) do
    area = %Rect{x: 0, y: 0, width: frame.width, height: frame.height}

    cond do
      frame.width < 20 or frame.height < 6 ->
        [{%Paragraph{text: "terminal too small", wrap: true}, area}]

      # The terminal no longer shows the last frame, so the blank one makes
      # the next frame draw every cell.
      model.repaint ->
        [{%Clear{}, area}]

      model.agents_view ->
        agents_view(model, area)

      true ->
        main(model, area)
    end
  end

  defp main(model, area) do
    rows = Model.rows(model)

    [_panes, queue, widgets, input, questions, status] =
      Layout.split(area, :vertical, [
        {:fill, 1},
        {:length, rows.queue},
        {:length, rows.widgets},
        {:length, rows.input},
        {:length, rows.questions},
        {:length, 1}
      ])

    panes = Model.panes(model, rows)

    transcript_rows(model, panes.transcript) ++
      selection_rows(model) ++
      diff_rows(model, panes.diff) ++
      [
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
      paste_rows(model, input) ++
      StatusLine.widgets(StatusLine.fit(StatusLine.items(model), status.width), status) ++
      queue_rows(model, queue) ++
      widget_rows(model, widgets, rows.panels) ++
      completion(model, input) ++
      question_rows(model, questions) ++
      picker(model, area) ++ usage_view(model, area) ++ dialog(model, area)
  end

  # Recolours the placeholders of pasted content inside the input box; a
  # borderless block only restyles the cells under it.
  defp paste_rows(model, %Rect{} = input) do
    inner = %Rect{
      x: input.x + 1,
      y: input.y + 1,
      width: max(input.width - 2, 0),
      height: max(input.height - 2, 0)
    }

    for rect <- Pastes.cells(ExRatatui.textarea_get_value(model.textarea), model.pastes, inner),
        do: {%Block{style: @paste}, rect}
  end

  # The `/agents-view` grid in place of the transcript, queue, widgets and
  # input; the inline question panel, status line and dialogs stay.
  defp agents_view(model, %Rect{} = area) do
    rows = Model.rows(model)
    grid = Model.agents_area(model, rows)
    questions = %Rect{area | y: grid.height, height: rows.questions}
    status = %Rect{area | y: area.height - 1, height: 1}
    view = model.agents_view
    focused = if model.dialogs == [], do: view.focused

    tiles =
      view.tiles
      |> Enum.zip(AgentsView.rects(length(view.tiles), grid))
      |> Enum.with_index()
      |> Enum.flat_map(fn {{tile, rect}, index} -> tile_rows(tile, rect, index == focused) end)

    tiles ++
      StatusLine.widgets(StatusLine.fit(StatusLine.items(model), status.width), status) ++
      question_rows(model, questions) ++ dialog(model, area)
  end

  defp tile_rows(tile, rect, focused?) do
    {transcript, input} = AgentsView.parts(rect)
    status = tile.status |> to_string() |> String.replace("_", " ")

    title =
      Line.new([Span.new(" #{tile.handle} ", style: chip(tile.color)), Span.new(" " <> status)])

    hint =
      if focused?,
        do: [
          %Title{content: "[tab] next  [enter] send  [esc] close", position: :bottom, style: @dim}
        ],
        else: []

    block = %Block{
      titles: [%Title{content: title} | hint],
      borders: [:all],
      border_style: if(focused?, do: %Style{fg: :cyan}, else: @dim)
    }

    [
      {block, rect},
      {Transcript.widget_list(tile.transcript, %Style{}), transcript},
      {%Textarea{
         state: tile.textarea,
         cursor_style: if(focused?, do: @selected, else: %Style{}),
         wrap_mode: :word_or_glyph,
         block: %Block{borders: [:top], border_style: @dim}
       }, input}
    ]
  end

  defp usage_view(%Model{usage_view: nil}, _area), do: []

  defp usage_view(%Model{usage_view: view}, area) do
    block = %Block{
      titles: [
        %Title{content: Line.new(usage_tabs(view.tab))},
        %Title{content: @usage_periods[view.report.period], alignment: :right},
        %Title{
          content: "[\u2190/\u2192] tab  [\u2191/\u2193] period  [esc] close",
          position: :bottom,
          style: @dim
        }
      ],
      borders: [:all]
    }

    content = usage_content(view, div(area.width * 95, 100) - @usage_fixed)
    [{%Popup{content: content, block: block, percent_width: 95, percent_height: 70}, area}]
  end

  defp usage_tabs(selected) do
    @usage_tabs
    |> Enum.map(fn {tab, name} ->
      Span.new(" #{name} ", style: if(tab == selected, do: @selected, else: @dim))
    end)
    |> Enum.intersperse(Span.new("\u2502"))
  end

  defp usage_content(%{report: %{totals: %{requests: 0}, first_recorded: nil}}, _width),
    do: %Paragraph{text: "No usage recorded yet"}

  defp usage_content(%{report: %{totals: %{requests: 0}, first_recorded: first}}, _width),
    do: %Paragraph{text: "No usage in this period, recording since #{local_date(first)}"}

  defp usage_content(view, label_width) do
    rows = UsageView.rows(view, max(label_width, 8))

    widest =
      rows |> Enum.map(fn {_label, total} -> total.tokens end) |> Enum.max(fn -> 1 end) |> max(1)

    %Table{
      header: ["", "tokens", "", "cost", "req"],
      rows:
        Enum.map(rows, fn {label, total} ->
          [
            label
            | usage_cells(total, String.duplicate("\u2588", round(total.tokens * 10 / widest)))
          ]
        end),
      footer: ["total" | usage_cells(view.report.totals, "")],
      widths: [{:fill, 1}, {:length, 6}, {:length, 10}, {:length, 22}, {:length, 5}],
      header_style: @dim
    }
  end

  defp usage_cells(total, bar) do
    [
      UsageView.format_tokens(total.tokens),
      bar,
      UsageView.format_cost(total),
      Integer.to_string(total.requests)
    ]
  end

  defp local_date(utc) do
    {date, _time} =
      utc
      |> DateTime.to_naive()
      |> NaiveDateTime.to_erl()
      |> :calendar.universal_time_to_local_time()

    date |> Date.from_erl!() |> Date.to_iso8601()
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

  defp transcript_rows(%Model{transcript: t, focus: focus}, area) do
    [list, bar] = Layout.split(area, :horizontal, [{:fill, 1}, {:length, 1}])

    list_widget =
      Transcript.widget_list(t, if(focus == :transcript, do: @selected, else: %Style{}))

    [{list_widget, list} | scrollbar(Transcript.total_height(t), t.scroll, bar)]
  end

  # A style-only block keeps the cells' text and reverses their colors.
  defp selection_rows(%Model{selection: nil}), do: []

  # Vim's visual mode also marks its cursor, which a fresh selection is all of.
  defp selection_rows(%Model{vim: visual, selection: %Selection{cursor: {x, y}}} = model)
       when visual in [:visual, :visual_line] do
    rects = Selection.rects(Model.visual_selection(model))

    for(rect <- rects, do: {%Block{style: @selected}, rect}) ++
      [{%Block{style: @cursor}, %Rect{x: x, y: y, width: 1, height: 1}}]
  end

  defp selection_rows(%Model{selection: selection}),
    do: for(rect <- Selection.rects(selection), do: {%Block{style: @selected}, rect})

  defp diff_rows(_model, nil), do: []

  defp diff_rows(model, area),
    do: DiffView.widgets(model.diff, model.diff_scroll, area, model.focus == :diff)

  defp scrollbar(total, _scroll, area) when total <= area.height, do: []

  # `content_length` counts scroll positions, so the thumb reaches the end at
  # the last offset where the bottom entry is fully visible.
  defp scrollbar(total, scroll, area) do
    [
      {%Scrollbar{
         content_length: total - area.height + 1,
         position: scroll,
         viewport_content_length: area.height,
         track_style: @dim
       }, area}
    ]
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

  # The panel blocks on top, then the widget lines, then the blank row kept
  # above the input.
  defp widget_rows(_model, %Rect{height: 0}, _panel_rows), do: []

  defp widget_rows(model, %Rect{} = area, panel_rows) do
    lines =
      for {source, key, line} <- Model.widget_lines(model),
          do: widget_line(source, key, line, area.width)

    text = %Rect{area | y: area.y + panel_rows, height: area.height - panel_rows}

    text_rows =
      if lines == [],
        do: [],
        else: [{%Paragraph{text: lines, block: %Block{padding: {0, 0, 0, 1}}}, text}]

    panel_blocks(Model.panels(model), %Rect{area | height: panel_rows}) ++ text_rows
  end

  # Stacks the panels in `area`, shrinking the last one that fits partly and
  # dropping the rest.
  defp panel_blocks(panels, %Rect{} = area) do
    panels
    |> Enum.flat_map_reduce(area.y, fn panel, y ->
      height = min(PanelView.height(panel), area.y + area.height - y)

      if height >= 3,
        do: {PanelView.widgets(panel, %Rect{area | y: y, height: height}), y + height},
        else: {[], y}
    end)
    |> elem(0)
  end

  defp widget_line("core", "todo", text, _width), do: TodoView.line(text)

  defp widget_line("core", "agents", %{handle: handle, color: color, text: text}, _width),
    do: Line.new([Span.new(" #{handle} ", style: chip(color)), Span.new(" " <> text)])

  defp widget_line(_source, _key, text, _width), do: Line.new([Span.new(text)])

  # The agent's `#rrggbb` color as the name's background, with black or white
  # text, whichever reads better on it.
  defp chip(nil), do: %Style{modifiers: [:bold]}

  defp chip("#" <> hex) do
    {:ok, <<r, g, b>>} = Base.decode16(hex, case: :mixed)
    fg = if r * 299 + g * 587 + b * 114 > 128_000, do: :black, else: :white
    %Style{fg: fg, bg: {:rgb, r, g, b}, modifiers: [:bold]}
  end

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
        %{kind: kind, input: input} when kind in [:api_key, :secret] ->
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
    {content, hint} = hint_rows(content, hint(picker))

    block = %Block{
      titles:
        picker_titles(picker, title) ++
          [%Title{content: hint, position: :bottom, style: @dim}],
      borders: [:all]
    }

    block =
      if picker.kind == :settings,
        do: %{block | border_type: :rounded, border_style: %Style{fg: :cyan}},
        else: block

    [{%Popup{content: content, block: block, percent_width: picker_width(picker.kind)}, area}]
  end

  @wide_pickers [:mcp, :mcp_tools, :tools, :jobs, :job_output, :panels, :panel] ++
                  [:sessions, :project_sessions, :plugins, :plugin]

  defp picker_width(:settings), do: 95
  defp picker_width(kind) when kind in @wide_pickers, do: 85
  defp picker_width(kind) when kind in [:models, :skills], do: 70
  defp picker_width(_kind), do: 60

  # A two-line hint puts its first line on the content's last row, above the border's line.
  defp hint_rows(content, hint) do
    case String.split(hint, "\n") do
      [line] ->
        {content, line}

      [first, last] ->
        title = %Title{content: first, position: :bottom, style: @dim}
        {%{content | block: %Block{titles: [title]}}, last}
    end
  end

  defp hint(%{kind: :mcp}),
    do: "[enter] tools [space] on/off [^k] always on\n[^r] reconnect [^f] refresh [^l] auth"

  defp hint(%{kind: :mcp_tools}), do: "[space] toggle  [esc] back"

  defp hint(%{kind: :plugins}),
    do: "[enter] details  [space] stop/start  [^r] restart  [esc] close"

  defp hint(%{kind: :plugin}), do: "[enter] edit setting  [del] reset  [esc] back"
  defp hint(%{kind: :tools}), do: "[esc] close"
  defp hint(%{kind: :skills}), do: "[space] on/off  [enter] use  [esc] close"
  defp hint(%{kind: :agents}), do: "[enter] view  [ctrl+x] stop  [esc] close"
  defp hint(%{kind: :jobs}), do: "[enter] output  [ctrl+x] kill  [esc] close"
  defp hint(%{kind: :job_output}), do: "[esc] back"

  defp hint(%{kind: :panels}),
    do: "[enter] open/activate  [ctrl+x] deactivate  [del] delete saved  [esc] close"

  defp hint(%{kind: :panel, panel: panel}) do
    action =
      if match?([_ | _], panel["structure"]["actions"]), do: "[enter] run action  ", else: ""

    "updated by #{panel["updated_by"] || "-"}  #{action}[esc] back"
  end

  defp hint(%{kind: :settings}),
    do: "[\u2190/\u2192] tab  [enter] toggle or edit  [del] reset  [esc] close"

  defp hint(_picker), do: "[enter] select  [esc] close"

  defp picker_titles(%{kind: :settings, query: ""} = picker, title) do
    [
      %Title{content: Line.new(setting_tabs(picker))},
      %Title{
        content: title,
        alignment: :right,
        style: %Style{fg: :cyan, modifiers: [:bold]}
      }
    ]
  end

  defp picker_titles(_picker, title), do: [%Title{content: title}]

  # A yellow count marks tabs with changed settings.
  defp setting_tabs(picker) do
    picker
    |> Picker.setting_tabs()
    |> Enum.map(fn {tab, changed} ->
      style =
        if tab == picker.tab,
          do: %Style{fg: :black, bg: :cyan, modifiers: [:bold]},
          else: @dim

      [Span.new(" #{tab_name(tab)} ", style: style)] ++
        if changed > 0, do: [Span.new("\u25cf#{changed} ", style: %Style{fg: :yellow})], else: []
    end)
    |> Enum.intersperse([Span.new("\u2502", style: @dim)])
    |> Enum.concat()
  end

  defp tab_name("tui"), do: "TUI"
  defp tab_name(tab), do: tab |> String.replace("_", " ") |> String.capitalize()

  defp title(%{kind: :sessions}), do: "resume session"
  defp title(%{kind: :project_sessions}), do: "project sessions"
  defp title(%{kind: :messages}), do: "fork from message"
  defp title(%{kind: :models}), do: "select model"
  defp title(%{kind: :settings}), do: "settings"

  defp title(%{kind: :skills, all: items}),
    do: "select skill (#{Enum.count(items, &elem(&1, 1).enabled)}/#{length(items)} on)"

  defp title(%{kind: :tools, all: items}), do: "tools (#{length(items)})"
  defp title(%{kind: :mcp}), do: "MCP servers"
  defp title(%{kind: :plugins}), do: "plugins"

  defp title(%{kind: :plugin, plugin: plugin}) do
    reason = if plugin.reason, do: ": " <> plugin.reason, else: ""
    "#{plugin.id}  #{plugin.scope}  #{plugin.status}#{reason}"
  end

  defp title(%{kind: :login}), do: "sign in to"
  defp title(%{kind: :logout}), do: "sign out of"
  defp title(%{kind: :agents}), do: "team agents"
  defp title(%{kind: :jobs, all: items}), do: "background jobs (#{length(items)})"

  defp title(%{kind: :panels}), do: "panels"
  defp title(%{kind: :panel, panel: %{"structure" => s}}), do: ~s(#{s["title"]}  #{s["name"]})

  defp title(%{kind: :job_output, job: job}),
    do: "#{job.id} #{Jobs.status_text(job.status)}: #{job.summary}"

  defp title(%{kind: :mcp_tools, server: server, all: items}),
    do: "#{server} tools (#{Enum.count(items, &elem(&1, 1).enabled)}/#{length(items)} on)"

  defp empty_label(%{query: query}) when query != "", do: "no matches"
  defp empty_label(%{kind: :sessions}), do: "no sessions"
  defp empty_label(%{kind: :project_sessions}), do: "no saved sessions in this project"
  defp empty_label(%{kind: :messages}), do: "no messages"
  defp empty_label(%{kind: :models}), do: "no models: run /login to add a provider"
  defp empty_label(%{kind: :login}), do: "no providers"
  defp empty_label(%{kind: :logout}), do: "not signed in to any provider"
  defp empty_label(%{kind: :skills}), do: "no skills found"
  defp empty_label(%{kind: :tools}), do: "no tools registered"
  defp empty_label(%{kind: :jobs}), do: "no background jobs"
  defp empty_label(%{kind: :job_output}), do: "no output yet"
  defp empty_label(%{kind: :panel}), do: "no fields"
  defp empty_label(%{kind: :mcp}), do: "no MCP servers declared"
  defp empty_label(%{kind: :plugins}), do: "no plugins declared"
  defp empty_label(%{kind: :plugin, plugin: %{manifest: nil}}), do: "not installed yet"
  defp empty_label(%{kind: :plugin}), do: "this plugin provides nothing"
  defp empty_label(%{kind: :mcp_tools}), do: "no tools cached yet: refresh the server"
end
