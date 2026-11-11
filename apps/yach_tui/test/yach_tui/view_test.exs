defmodule YachTui.ViewTest do
  use ExUnit.Case, async: true

  alias ExRatatui.Frame
  alias ExRatatui.Widgets.Paragraph
  alias Sycophant.Message
  alias YachTui.Model
  alias YachTui.View

  setup do
    {m, _} =
      Model.new("abcdef1234567", textarea: ExRatatui.textarea_new(), width: 100, height: 30)

    attach = %{
      info: %{id: "abcdef1234567", root_session_id: "r", model: "fake:model", cwd: "/tmp"},
      status: :idle,
      history: [
        %Yach.Store.Message{id: "u1", message: Message.user("question here")},
        %Yach.Store.Message{
          id: "a1",
          message: %Message{role: :assistant, content: "answer **here**"}
        }
      ],
      queue: []
    }

    {m, _} = Model.effect_result(m, :attach, attach)
    %{m: m}
  end

  test "renders transcript, status line and input", %{m: m} do
    screen = draw(m)
    assert screen =~ "> question here"
    assert screen =~ "answer"
    assert screen =~ "fake:model"
    assert screen =~ "idle"
    assert screen =~ "abcdef12"
    refute screen =~ "abcdef123"
  end

  test "status line shows activity, elapsed time and notices", %{m: m} do
    screen = draw(%{m | status: :running_tools, elapsed: 7, notice: "queue full"})
    assert screen =~ "running tools"
    assert screen =~ "7s"
    assert screen =~ "queue full"
    refute draw(m) =~ "0s"
  end

  test "status line says when thinking is hidden", %{m: m} do
    refute draw(m) =~ "thinking hidden"
    hidden = %{m | transcript: YachTui.Transcript.set_reasoning(m.transcript, false)}
    assert draw(hidden) =~ "thinking hidden"
  end

  test "the status line is the row right below the input box", %{m: m} do
    rows = m |> draw() |> String.split("\n", trim: true)
    bottom = Enum.find_index(rows, &String.starts_with?(&1, "\u2514"))
    assert Enum.at(rows, bottom + 1) =~ "idle"
    assert Enum.count(rows, &(&1 =~ "idle")) == 1
  end

  test "plugin segments align right and the lowest priority drops first", %{m: m} do
    m = %{
      m
      | notice: "queue full",
        segments: %{
          {"p", "branch"} => %{text: "main*", color: :yellow, align: :right, priority: 0},
          {"p", "low"} => %{text: "LOWSEG", color: nil, align: :left, priority: -10}
        }
    }

    status = m |> draw() |> String.split("\n", trim: true) |> List.last()
    assert String.ends_with?(String.trim_trailing(status), "main*")
    assert String.length(String.trim_trailing(status)) == 100
    assert status =~ "LOWSEG"

    narrow = m |> draw(40) |> String.split("\n", trim: true) |> List.last()
    refute narrow =~ "LOWSEG"
    assert narrow =~ "idle"
    assert narrow =~ "queue full"
  end

  test "shows at most three queued prompts above the input", %{m: m} do
    two = queue(m, 2)
    assert two |> draw() |> count("queued:") == 2
    assert two |> draw() =~ "queued: prompt 1"
    assert m |> queue(4) |> draw() |> count("queued:") == 3
  end

  test "renders an open picker over the transcript", %{m: m} do
    sessions = [
      %{
        id: "zzzzzzzz99",
        root_session_id: "r",
        model: "other:m",
        updated_at: ~U[2026-10-06 10:00:00Z]
      }
    ]

    screen = m |> Model.open_picker(:sessions, sessions) |> draw()
    assert screen =~ "resume session"
    assert screen =~ "zzzzzzzz  other:m"

    assert m |> Model.open_picker(:sessions, []) |> draw() =~ "no sessions"
    assert m |> Model.open_picker(:messages, []) |> draw() =~ "no messages"
  end

  test "shows the command menu right above the input", %{m: m} do
    commands = [{"/models", "switch the model"}, {"/new", "start a fresh session"}]
    menu = %{m | completion: YachTui.Completion.match(commands, "/")}
    lines = menu |> draw() |> String.split("\n")

    assert Enum.at(lines, 30 - 1 - 3 - 3) =~ "/models  switch the model"
    assert Enum.at(lines, 30 - 1 - 3 - 2) =~ "/new     start a fresh session"

    refute draw(%{m | completion: YachTui.Completion.match(commands, "/x")}) =~ "/models"
    refute draw(%{menu | focus: :transcript}) =~ "/models"
  end

  test "shows a transcript scrollbar only when the history overflows", %{m: m} do
    refute draw(m) =~ "\u25B2"

    rows = m |> Model.resize(100, 8) |> draw(100, 8) |> String.split("\n")
    assert rows |> Enum.at(0) |> String.last() == "\u25B2"
    assert rows |> Enum.at(3) |> String.last() == "\u25BC"
    assert rows |> Enum.at(2) |> String.last() == "\u2588"
  end

  test "asks for a bigger terminal below 20x6", %{m: m} do
    assert draw(m, 19, 5) =~ "terminal too small"
    refute draw(m, 19, 5) =~ "question"
  end

  @db_options [
    %{label: "Postgres", description: "Managed, already in the stack"},
    %{label: "SQLite", description: "Zero setup, single writer"},
    %{label: "MySQL", description: nil}
  ]

  test "a select request renders as a panel between the input and the status line", %{m: m} do
    screen = m |> select(@db_options) |> draw()
    rows = String.split(screen, "\n")
    input = Enum.find_index(rows, &String.starts_with?(&1, "\u250c/tmp"))
    panel = Enum.find_index(rows, &String.starts_with?(&1, "\u250cask_user_question"))

    assert input < panel
    assert Enum.at(rows, panel + 1) =~ "Which database?"
    assert Enum.at(rows, panel + 3) =~ "> Postgres"
    assert Enum.at(rows, panel + 4) =~ "Managed, already in the stack"
    assert Enum.at(rows, panel + 8) =~ "Type your own answer"
    assert List.last(rows) =~ "idle"

    assert screen =~ "question here"
  end

  test "select panel explains how to choose an option", %{m: m} do
    assert m |> select(@db_options) |> draw() =~ "[up/down] choose"
  end

  test "a multi select marks checked rows and names the toggle key", %{m: m} do
    screen = m |> select(@db_options, multi: true, checked: [1]) |> draw()
    assert screen =~ "> [ ] Postgres"
    assert screen =~ "  [x] SQLite"
    assert screen =~ "[space] toggle"
  end

  test "the question panel takes rows from the transcript", %{m: m} do
    panel = m |> select(@db_options) |> Model.resize(100, 30)
    assert Model.rows(m).questions == 0
    assert Model.rows(panel).questions > 0
    assert panel.transcript.viewport < m.transcript.viewport
  end

  test "a short terminal scrolls the panel to keep the highlighted row visible", %{m: m} do
    screen = m |> select(@db_options, selected: 3) |> draw(100, 12)
    assert screen =~ "Type your own answer"
    refute screen =~ "Which database?"
  end

  test "typing a free answer shows it in the panel", %{m: m} do
    screen = m |> select(@db_options, input: "zig") |> draw()
    assert screen =~ "> zig"
    refute screen =~ "Type your own answer"
  end

  defp select(m, options, opts \\ []) do
    request = %{
      request_id: make_ref(),
      kind: :select,
      prompt: "Which database?",
      source: "ask_user_question",
      options: options,
      multi: Keyword.get(opts, :multi, false),
      selected: Keyword.get(opts, :selected, 0),
      checked: MapSet.new(Keyword.get(opts, :checked, []))
    }

    request = if opts[:input], do: Map.put(request, :input, opts[:input]), else: request
    %{m | dialogs: [request]}
  end

  defp queue(m, n) do
    Enum.reduce(1..n, m, fn i, m ->
      {m, []} = Model.effect_result(m, {:prompt, "prompt #{i}"}, {:queued, "q#{i}"})
      m
    end)
  end

  test "a blank row separates widgets from the input box", %{m: m} do
    m = %{m | widgets: %{{"core", "todo"} => ["tasks 0/1 done", "\u25CB write tests"]}}
    rows = m |> draw() |> String.split("\n")
    task = Enum.find_index(rows, &(&1 =~ "write tests"))
    assert String.trim(Enum.at(rows, task + 1)) == ""
    assert Enum.at(rows, task + 2) =~ "\u250C"
  end

  test "draws a panel as a bordered block above the widget lines", %{m: m} do
    panel = %{
      title: "Test board",
      updated_by: "reviewer",
      fields: [
        %{label: "suite", type: "status", value: "ok"},
        %{label: "note", type: "text", value: String.duplicate("long ", 40)},
        %{label: "cov", type: "gauge", value: 82}
      ]
    }

    m = %{
      m
      | widgets: %{
          {"core", "panel:test-board"} => [panel],
          {"core", "todo"} => ["tasks 0/1 done"]
        }
    }

    rows = m |> draw(60) |> String.split("\n")
    top = Enum.find_index(rows, &(&1 =~ "Test board"))

    assert Enum.at(rows, top) =~ ~r/^╭ Test board ─+ reviewer ╮$/u
    assert Enum.at(rows, top + 1) =~ ~r/^│suite ok · note long.*…│$/u
    assert Enum.at(rows, top + 2) =~ ~r/^│cov 82% ─+│$/u
    assert Enum.at(rows, top + 3) =~ ~r/^╰─+╯$/u
    assert Enum.at(rows, top + 4) =~ "tasks 0/1 done"
    assert String.trim(Enum.at(rows, top + 5)) == ""
  end

  test "pads the agents widget and paints each name in its agent's color", %{m: m} do
    lines = [
      %{handle: "scout-1", color: "#ff8800", text: "idle $0.0100"},
      %{handle: "scout-2", color: nil, text: "generating $-"}
    ]

    m = %{m | widgets: %{{"core", "agents"} => lines}}
    widgets = View.render(m, %Frame{width: 100, height: 30})

    {%Paragraph{text: text}, rect} =
      Enum.find(widgets, &match?({%Paragraph{block: %{padding: {0, 0, 0, 1}}}, _}, &1))

    assert rect.height == 5
    assert [blank, painted, plain, blank] = text
    assert Enum.map_join(blank.spans, & &1.content) == ""
    assert [%{content: " scout-1 ", style: chip}, %{content: " idle $0.0100"}] = painted.spans
    assert chip.bg == {:rgb, 255, 136, 0}
    assert chip.fg == :black
    assert [%{content: " scout-2 ", style: %{bg: nil}} | _] = plain.spans

    rows = m |> draw() |> String.split("\n")
    row = Enum.find_index(rows, &(&1 =~ "scout-1"))
    assert String.trim(Enum.at(rows, row - 1)) == ""
    assert String.trim(Enum.at(rows, row + 2)) == ""
  end

  test "the diff panel docks on the configured side of the transcript", %{m: m} do
    files = [%{path: "lib/a.ex", added: 1, removed: 0, lines: ["@@ -1 +1,2 @@", "+added line"]}]

    event = %Yach.Event{
      session_id: "abcdef1234567",
      type: :vcs_changed,
      data: %{vcs: %Yach.VCS{files: files}}
    }

    {m, []} = Model.apply_event(%{m | diff_side: :right}, event)
    rows = m |> draw() |> String.split("\n")
    assert Enum.at(rows, 0) =~ ~r/^.{50,}╭ changes · 1 file \+1 -0/
    assert Enum.any?(rows, &(&1 =~ ~r/> question here.*│/))
    assert Enum.at(rows, 3) =~ "+added line"

    left = Model.resize(%{m | diff_side: :left}, 100, 30)
    assert left |> draw() |> String.split("\n") |> Enum.at(3) =~ ~r/^│\+added line/u

    bottom = Model.resize(%{m | diff_side: :bottom}, 100, 30)
    rows = bottom |> draw() |> String.split("\n")
    panel = Enum.find_index(rows, &(&1 =~ "changes · 1 file"))
    assert Enum.find_index(rows, &(&1 =~ "> question here")) < panel
    assert panel < Enum.find_index(rows, &String.starts_with?(&1, "\u250c/tmp"))

    assert draw(Model.resize(%{m | diff_side: nil}, 100, 30)) =~ "> question here"
    refute draw(Model.resize(%{m | diff_side: nil}, 100, 30)) =~ "changes ·"
  end

  defp draw(m, width \\ 100, height \\ 30) do
    terminal = ExRatatui.init_test_terminal(width, height)
    :ok = ExRatatui.draw(terminal, View.render(m, %Frame{width: width, height: height}))
    ExRatatui.get_buffer_content(terminal)
  end

  defp count(screen, text), do: length(String.split(screen, text)) - 1
end
