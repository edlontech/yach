defmodule YachTui.ModelTest do
  use ExUnit.Case, async: true

  alias ExRatatui.Event.Key
  alias ExRatatui.Event.Mouse
  alias ExRatatui.Frame
  alias Sycophant.Message
  alias Sycophant.ToolCall
  alias Yach.Error.Invalid.SessionBusy
  alias Yach.Error.Invalid.SessionNotFound
  alias YachTui.Model
  alias YachTui.Picker
  alias YachTui.Selection
  alias YachTui.Transcript
  alias YachTui.View

  @call %ToolCall{id: "c1", name: "read", arguments: %{"path" => "a.ex"}}

  setup do
    {m, effects} =
      Model.new("session-1", textarea: ExRatatui.textarea_new(), width: 80, height: 24)

    {m, []} = Model.effect_result(m, :attach, attach_result())
    %{m: m, effects: effects}
  end

  describe "attach" do
    test "new/2 asks to attach and attach loads the session", %{m: m, effects: effects} do
      assert effects == [:attach]
      assert {m.model_name, m.cwd, m.status} == {"fake:m", "/tmp", :idle}
      assert [%{kind: :user, text: "hi"}] = m.transcript.entries
      assert m.transcript.viewport == 24 - 1 - 0 - 3
    end

    test "attach shows the session's current widgets", %{m: m} do
      widgets = %{{"core", "todo"} => ["tasks 0/1 done"]}
      {m, _effects} = Model.effect_result(m, :attach, attach_result(widgets: widgets))
      assert m.widgets == widgets
      {m, _effects} = Model.effect_result(m, :attach, attach_result())
      assert m.widgets == %{}
    end

    test "widget rows grow by each panel's block height beyond the todo cap", %{m: m} do
      todo = for i <- 1..7, do: "line #{i}"
      panel = %{title: "Board", updated_by: nil, fields: []}

      {m, _} =
        Model.effect_result(m, :attach, attach_result(widgets: %{{"core", "todo"} => todo}))

      assert Model.rows(m).widgets == 5 + 1

      widgets = %{
        {"core", "todo"} => todo,
        {"core", "panel:a"} => [panel],
        {"core", "panel:b"} => [panel]
      }

      {m, _} = Model.effect_result(m, :attach, attach_result(widgets: widgets))
      assert %{widgets: 12, panels: 6} = Model.rows(m)
      assert Model.panels(m) == [panel, panel]
      refute Enum.any?(Model.widget_lines(m), &match?({"core", "panel:" <> _, _}, &1))

      big = %{panel | fields: [%{label: "t", type: "table", columns: ["c"], value: [["x"]]}]}

      {m, _} =
        Model.effect_result(m, :attach, attach_result(widgets: %{{"core", "panel:a"} => [big]}))

      assert %{panels: 4} = Model.rows(m)

      tall = %{big | fields: [%{hd(big.fields) | value: List.duplicate(["x"], 10)}]}

      {m, _} =
        Model.effect_result(m, :attach, attach_result(widgets: %{{"core", "panel:a"} => [tall]}))

      assert %{panels: 12} = Model.rows(m)
    end

    test "attaching to a busy session starts the clock, an idle one stops it", %{m: m} do
      {m, effects} = Model.effect_result(m, :attach, attach_result(status: :generating))
      assert effects == [{:timer, :start}]
      {m, []} = Model.effect_result(m, {:timer, :start}, {:ok, :tref})
      assert {_m, [{:timer, :stop}]} = Model.effect_result(m, :attach, attach_result())
    end

    test "attaching while tools run keeps their calls pending", %{m: m} do
      history = [
        row("u1", Message.user("go")),
        row("a1", %Message{role: :assistant, content: "", tool_calls: [@call]})
      ]

      {busy, _} =
        Model.effect_result(m, :attach, attach_result(status: :running_tools, history: history))

      assert %{kind: :tool, status: :pending} = List.last(busy.transcript.entries)

      {idle, _} = Model.effect_result(m, :attach, attach_result(history: history))
      assert %{kind: :tool, status: :interrupted} = List.last(idle.transcript.entries)
    end

    test "attach replays the session's segments", %{m: m} do
      segments = %{{"p", "k"} => %{text: "t", color: nil, align: :left, priority: 0}}
      {m, _} = Model.effect_result(m, :attach, Map.put(attach_result(), :segments, segments))
      assert m.segments == segments
    end

    test "a failed attach shows a notice", %{m: m} do
      {m, []} = Model.effect_result(m, :attach, {:error, %SessionNotFound{session_id: "x"}})
      assert m.notice =~ "x"
    end
  end

  describe "apply_event/3" do
    test "a full turn streams into the transcript", %{m: m} do
      {m, [{:timer, :start}]} = event(m, :turn_started, %{turn_id: "t"})
      {m, []} = Model.effect_result(m, {:timer, :start}, {:ok, :tref})
      {m, []} = event(m, :message, %{message: row("u2", Message.user("read it"))})
      {m, []} = event(m, :status_changed, %{status: :generating})
      {m, []} = event(m, :reasoning_delta, %{text: "thinking"})
      {m, []} = event(m, :text_delta, %{text: "let me"})

      {m, []} =
        event(m, :message, %{
          message: row("a2", %Message{role: :assistant, content: "let me", tool_calls: [@call]})
        })

      {m, []} = event(m, :tool_call_started, %{tool_call: @call})
      {m, []} = event(m, :status_changed, %{status: :running_tools})
      {m, []} = event(m, :tool_call_finished, %{tool_call: @call, result: {:ok, "body"}})
      {m, []} = event(m, :status_changed, %{status: :idle})
      {m, [{:timer, :stop}]} = event(m, :turn_finished, %{turn_id: "t", outcome: :completed})

      assert Enum.map(m.transcript.entries, & &1.kind) ==
               [:user, :user, :reasoning, :assistant, :tool]

      assert m.status == :idle
      assert m.turn_started_at == nil
    end

    test "deltas while idle are ignored", %{m: m} do
      {m2, []} = event(m, :text_delta, %{text: "late"})
      assert m2.transcript == m.transcript
    end

    test "deltas while busy only measure when the mailbox is quiet", %{m: m} do
      {m, []} = event(m, :status_changed, %{status: :generating})

      {m, []} =
        Model.apply_event(
          m,
          %Yach.Event{session_id: "session-1", type: :text_delta, data: %{text: "x"}},
          false
        )

      assert List.last(m.transcript.entries).dirty?
      {m, []} = event(m, :status_changed, %{status: :generating})
      refute List.last(m.transcript.entries).dirty?
    end

    test "a retry drops the partial reply and shows the error with the attempt", %{m: m} do
      {m, []} = event(m, :status_changed, %{status: :generating})
      {m, []} = event(m, :text_delta, %{text: "partial"})
      error = %RuntimeError{message: "overloaded"}
      data = %{error: error, attempt: 1, max: 3, delay: 2_000}
      {m, []} = event(m, :model_retry, data)

      assert %{kind: :notice, status: :error, text: "overloaded \u00b7 retrying 1/3 in 2s"} =
               List.last(m.transcript.entries)

      refute Enum.any?(m.transcript.entries, &(&1.kind == :assistant))
    end

    test "cancelled and failed turns, and errors, add notices", %{m: m} do
      {m, []} = event(m, :turn_finished, %{turn_id: "t", outcome: :cancelled})
      {m, []} = event(m, :error, %{error: %RuntimeError{message: "provider down"}})
      {m, []} = event(m, :turn_finished, %{turn_id: "t", outcome: :error})

      assert m.transcript.entries |> Enum.drop(1) |> Enum.map(&{&1.kind, &1.text}) == [
               notice: "cancelled",
               notice: "provider down",
               notice: "turn failed"
             ]
    end

    test "a loaded skill adds a skill entry", %{m: m} do
      {m, []} = event(m, :skill_loaded, %{name: "elixir", path: "/p/SKILL.md", source: :model})
      assert %{kind: :skill, text: "elixir", result: :model} = List.last(m.transcript.entries)
    end

    test "mirrors the prompt queue without duplicates", %{m: m} do
      {m, []} = Model.effect_result(m, {:prompt, "one"}, {:queued, "q1"})
      {m, []} = event(m, :prompt_queued, %{prompt_id: "q1", text: "one"})
      {m, []} = event(m, :prompt_queued, %{prompt_id: "q2", text: "two"})
      assert Enum.map(m.queue, & &1.prompt_id) == ["q1", "q2"]
      assert m.transcript.viewport == 24 - 1 - 2 - 3

      {m, []} = event(m, :prompt_dequeued, %{prompt_id: "q1", reason: :started})
      assert m.queue == [%{prompt_id: "q2", text: "two"}]
    end

    test "ignores events from a previously attached session", %{m: m} do
      {m, []} = event(m, :status_changed, %{status: :generating})
      stale = %Yach.Event{session_id: "old", type: :status_changed, data: %{status: :idle}}
      assert {^m, []} = Model.apply_event(m, stale)
    end

    test "a restarted server triggers a re-attach", %{m: m} do
      {m, effects} = event(m, :session_started, %{recovered: true, repaired_orphans: 0})
      assert effects == [:attach]
      assert m.notice == "session recovered"
    end
  end

  describe "effect_result/3" do
    test "prompt outcomes", %{m: m} do
      assert {^m, []} = Model.effect_result(m, {:prompt, "hi"}, :ok)

      {busy, []} =
        Model.effect_result(m, {:prompt, "keep me"}, {:error, %SessionBusy{session_id: "s"}})

      assert busy.notice == "queue full"
      assert ExRatatui.textarea_get_value(busy.textarea) == "keep me"

      {gone, effects} =
        Model.effect_result(m, {:prompt, "x"}, {:error, %SessionNotFound{session_id: "s"}})

      assert effects == [{:resume, "session-1"}]
      assert gone.notice == "session gone, resuming"
    end

    test "session actions switch on success and notify on failure", %{m: m} do
      for effect <- [{:start, model: "fake:m"}, {:resume, "s2"}, {:fork, "row"}] do
        assert {_m, [{:switch, "s2"}]} = Model.effect_result(m, effect, {:ok, "s2"})

        {failed, []} =
          Model.effect_result(m, effect, {:error, %SessionNotFound{session_id: "s2"}})

        assert failed.notice =~ "s2"
      end
    end

    test "switching re-attaches and warns when the old session is busy", %{m: m} do
      {switched, [:attach]} = Model.effect_result(m, {:switch, "abcdefgh-123"}, :ok)
      assert switched.session_id == "abcdefgh-123"
      assert switched.notice == "switched to abcdefgh"

      {busy, []} = event(m, :status_changed, %{status: :generating})
      {switched, [:attach]} = Model.effect_result(busy, {:switch, "abcdefgh-123"}, :ok)
      assert switched.notice == "switched to abcdefgh; previous session still running"
    end

    test "session list opens the picker; timer and fire-and-forget results", %{m: m} do
      sessions = [session("s1")]
      {picked, []} = Model.effect_result(m, {:open_picker, :sessions}, sessions)
      assert {picked.focus, picked.picker.kind} == {:picker, :sessions}

      assert {^m, []} = Model.effect_result(m, :cancel, :ok)
      assert {^m, []} = Model.effect_result(m, {:dequeue, "q"}, :ok)
      {timed, []} = Model.effect_result(m, {:timer, :start}, {:ok, :tref})
      assert {%{timer: nil}, []} = Model.effect_result(timed, {:timer, :stop}, :ok)
    end

    test "each activity change restarts the elapsed clock", %{m: m} do
      {m, _} = event(m, :status_changed, %{status: :generating})
      m = %{m | elapsed: 42, turn_started_at: System.monotonic_time(:millisecond) - 42_000}

      {tools, _} = event(m, :status_changed, %{status: :running_tools})
      assert tools.elapsed == 0
      assert tools.turn_started_at > m.turn_started_at

      {same, []} = event(tools, :status_changed, %{status: :running_tools})
      assert same.turn_started_at == tools.turn_started_at

      {idle, []} = event(same, :status_changed, %{status: :idle})
      assert idle.status == :idle
      assert idle.turn_started_at == tools.turn_started_at
    end

    test "tick advances elapsed seconds only during a turn", %{m: m} do
      assert Model.tick(m).elapsed == 0
      m = %{m | turn_started_at: System.monotonic_time(:millisecond) - 3_500}
      assert Model.tick(m).elapsed == 3
    end
  end

  describe "handle_key/2 in the input" do
    test "Enter submits text and clears the input", %{m: m} do
      type(m, "hello")
      assert {:noreply, m, [{:prompt, "hello"}]} = Model.handle_key(m, key("enter"))
      assert ExRatatui.textarea_get_value(m.textarea) == ""
      assert {:noreply, _m, []} = Model.handle_key(m, key("enter"))
    end

    test "Enter runs slash commands", %{m: m} do
      assert {:noreply, _, [{:open_picker, :sessions}]} = submit(m, "/resume")

      assert {:noreply, _, [{:start, [model: "fake:m", cwd: "/tmp", mode: :ask, effort: nil]}]} =
               submit(m, "/new")

      assert {:stop, _, []} = submit(m, "/quit")
      assert {:noreply, _, []} = submit(m, "/help")
      assert {:noreply, _, [{:command, "tools", "a b"}]} = submit(m, "/tools a b")

      {:noreply, fork, []} = submit(m, "/fork")
      assert {fork.focus, fork.picker.kind} == {:picker, :messages}
      assert fork.picker.items == [{"user  hi", "u1"}]
    end

    test "Shift-Enter and Alt-Enter insert newlines and grow the input", %{m: m} do
      type(m, "a")
      {:noreply, m, []} = Model.handle_key(m, key("enter", ["shift"]))
      type(m, "b")
      {:noreply, m, []} = Model.handle_key(m, key("enter", ["alt"]))
      assert ExRatatui.textarea_get_value(m.textarea) == "a\nb\n"
      assert Model.rows(m).input == 5
      assert m.transcript.viewport == 24 - 1 - 5
    end

    test "a long line grows the input as it soft-wraps, up to the cap", %{m: m} do
      # The box is 80 wide, so 78 columns of text; ten 9-letter words fill
      # 99 columns and wrap once at a word boundary.
      type(m, Enum.map_join(1..10, " ", fn _ -> "abcdefghi" end))
      assert Model.rows(m).input == 4

      type(m, " " <> String.duplicate("x", 400))
      assert Model.rows(m).input == 8
    end

    test "Esc cancels, Ctrl-C quits, Tab moves to the transcript, releases are ignored", %{m: m} do
      assert {:noreply, _, [:cancel]} = Model.handle_key(m, key("esc"))
      assert {:stop, _, []} = Model.handle_key(m, key("c", ["ctrl"]))
      assert {:noreply, %{focus: :transcript}, []} = Model.handle_key(m, key("tab"))
      assert {:noreply, ^m, []} = Model.handle_key(m, %Key{code: "x", kind: "release"})
    end
  end

  describe "handle_mouse/2" do
    setup %{m: m} do
      m = Model.resize(m, 80, 10)
      %{m: overflowing(m)}
    end

    test "the wheel scrolls the transcript and stops following", %{m: m} do
      assert m.transcript.follow?
      bottom = m.transcript.scroll
      assert bottom > 0

      {m, []} = Model.handle_mouse(m, mouse("scroll_up", "", 0, 0))
      assert m.transcript.scroll == bottom - 3
      refute m.transcript.follow?

      {m, []} = Model.handle_mouse(m, mouse("scroll_down", "", 0, 0))
      assert m.transcript.scroll == bottom
      assert m.transcript.follow?
    end

    test "scrolling past either end clamps", %{m: m} do
      m =
        Enum.reduce(1..20, m, fn _, m ->
          elem(Model.handle_mouse(m, mouse("scroll_up", "", 0, 0)), 0)
        end)

      assert m.transcript.scroll == 0

      m =
        Enum.reduce(1..40, m, fn _, m ->
          elem(Model.handle_mouse(m, mouse("scroll_down", "", 0, 0)), 0)
        end)

      assert m.transcript.follow?
      assert m.transcript.scroll == Transcript.total_height(m.transcript) - m.transcript.viewport
    end

    test "clicking and dragging the scrollbar column jumps to that row", %{m: m} do
      {m, []} = Model.handle_mouse(m, mouse("down", "left", 79, 0))
      assert m.transcript.scroll == 0

      {m, []} = Model.handle_mouse(m, mouse("drag", "left", 79, m.transcript.viewport - 1))
      assert m.transcript.follow?
      assert m.transcript.scroll == Transcript.total_height(m.transcript) - m.transcript.viewport
    end

    test "mouse events outside the scrollbar column leave the transcript alone", %{m: m} do
      assert {%{transcript: t}, []} = Model.handle_mouse(m, mouse("down", "left", 10, 2))
      assert t == m.transcript
      assert Model.handle_mouse(m, mouse("down", "left", 79, m.transcript.viewport)) == {m, []}
    end

    test "a popup keeps the transcript still", %{m: m} do
      m = %{m | picker: Picker.models([%{spec: "fake:m", name: "fake"}], "fake:m")}
      assert Model.handle_mouse(m, mouse("scroll_up", "", 0, 0)) == {m, []}
      assert Model.handle_mouse(m, mouse("down", "left", 79, 0)) == {m, []}
      assert Model.handle_mouse(m, mouse("down", "left", 10, 2)) == {m, []}
    end

    test "dragging over the transcript selects text and releasing copies it", %{m: m} do
      {m, []} = Model.handle_mouse(m, mouse("down", "left", 10, 2))
      {m, []} = Model.handle_mouse(m, mouse("drag", "left", 200, 4))
      assert %Selection{anchor: {10, 2}, cursor: {78, 4}} = m.selection

      {m, [{:copy, %Selection{anchor: {10, 2}, cursor: {78, 4}}} = copy]} =
        Model.handle_mouse(m, mouse("up", "left", 200, 4))

      assert m.selection == nil
      {m, []} = Model.effect_result(m, copy, {:ok, "notice 1"})
      assert m.notice == "copied 8 characters"
    end

    test "a click without a drag copies nothing", %{m: m} do
      {m, []} = Model.handle_mouse(m, mouse("down", "left", 10, 2))
      assert {%{selection: nil}, []} = Model.handle_mouse(m, mouse("up", "left", 10, 2))
    end

    defp overflowing(m) do
      t = Transcript.from_history([], 79, m.transcript.viewport, true)
      t = Enum.reduce(1..20, t, &Transcript.notice(&2, "notice #{&1}"))
      %{m | transcript: t}
    end

    defp mouse(kind, button, x, y), do: %Mouse{kind: kind, button: button, x: x, y: y}
  end

  describe "command completion" do
    @commands [{"/models", "switch the model"}, {"/new", "start"}, {"/tools", "list tools"}]

    test "typing a slash loads the commands once and filters by prefix", %{m: m} do
      {:noreply, m, [:load_commands]} = Model.handle_key(m, key("/"))
      {m, []} = Model.effect_result(m, :load_commands, @commands)
      assert length(m.completion.items) == 3

      {:noreply, m, []} = Model.handle_key(m, key("n"))
      assert m.completion.items == [{"/new", "start"}]

      {:noreply, m, []} = Model.handle_key(m, key(" "))
      assert m.completion == nil
    end

    test "Enter runs the selected command, Up and Down move", %{m: m} do
      m = typed(m, "/")
      {:noreply, m, []} = Model.handle_key(m, key("down"))
      {:noreply, m, []} = Model.handle_key(m, key("down"))
      {:noreply, m, []} = Model.handle_key(m, key("up"))

      assert {:noreply, %{completion: nil}, [{:start, _}]} = Model.handle_key(m, key("enter"))
      assert ExRatatui.textarea_get_value(m.textarea) == ""
    end

    test "Tab completes the word and leaves the cursor after it", %{m: m} do
      m = typed(m, "/to")
      {:noreply, m, []} = Model.handle_key(m, key("tab"))
      assert {m.focus, m.completion} == {:input, nil}

      {:noreply, m, []} = Model.handle_key(m, key("x"))
      assert ExRatatui.textarea_get_value(m.textarea) == "/tools x"
    end

    test "with no match the keys keep their usual meaning", %{m: m} do
      m = typed(m, "/zz")
      assert m.completion.items == []
      assert {:noreply, _, [{:command, "zz", ""}]} = Model.handle_key(m, key("enter"))
    end

    test "pasting updates the menu", %{m: m} do
      m = typed(m, "/to")
      {m, []} = Model.paste(m, "ols a")
      assert m.completion == nil
      assert {:noreply, _, [{:command, "tools", "a"}]} = Model.handle_key(m, key("enter"))
    end
  end

  describe "file completion" do
    @files ["lib/app.ex", "lib/model.ex"]

    defp mention(m, text) do
      text
      |> String.graphemes()
      |> Enum.reduce(m, fn char, m ->
        case Model.handle_key(m, key(char)) do
          {:noreply, m, [:load_files]} ->
            {m, []} = Model.effect_result(m, :load_files, @files)
            m

          {:noreply, m, []} ->
            m
        end
      end)
    end

    test "an @ mention loads the files once and ranks them fuzzily", %{m: m} do
      assert {:noreply, m, [:load_files]} = Model.handle_key(m, key("@"))
      {m, []} = Model.effect_result(m, :load_files, @files)
      assert m.completion.items == [{"lib/app.ex", ""}, {"lib/model.ex", ""}]

      {:noreply, m, []} = Model.handle_key(m, key("m"))
      assert m.completion.items == [{"lib/model.ex", ""}]

      {:noreply, m, []} = Model.handle_key(m, key(" "))
      assert m.completion == nil
    end

    test "Tab replaces the mention with the path, keeping the text around it", %{m: m} do
      m = mention(m, "see  please")
      for _ <- 1..7, do: Model.handle_key(m, key("left"))
      m = mention(m, "@mod")

      {:noreply, m, []} = Model.handle_key(m, key("tab"))
      assert m.completion == nil
      {:noreply, m, _} = Model.handle_key(m, key("x"))
      assert ExRatatui.textarea_get_value(m.textarea) == "see lib/model.ex x please"
    end

    test "Enter picks the file instead of sending the prompt", %{m: m} do
      m = mention(m, "read @app")
      assert {:noreply, m, []} = Model.handle_key(m, key("enter"))
      assert ExRatatui.textarea_get_value(m.textarea) == "read lib/app.ex "

      assert {:noreply, _, [{:prompt, "read lib/app.ex"} | _]} =
               Model.handle_key(m, key("enter"))
    end
  end

  describe "reasoning toggle" do
    test "Ctrl-T and /thinking toggle reasoning, and the choice survives a re-attach", %{m: m} do
      {:noreply, m, []} = Model.handle_key(m, key("t", ["ctrl"]))
      refute m.transcript.reasoning?
      assert ExRatatui.textarea_get_value(m.textarea) == ""

      {m, _} = Model.effect_result(m, :attach, attach_result())
      refute m.transcript.reasoning?

      assert {:noreply, %{transcript: %{reasoning?: true}}, []} = submit(m, "/thinking")
    end
  end

  describe "edit in editor" do
    test "Ctrl-G edits the input and the saved text replaces it", %{m: m} do
      ExRatatui.textarea_insert_str(m.textarea, "draft")

      assert {:noreply, m, [{:edit_input, "draft"} = effect]} =
               Model.handle_key(m, key("g", ["ctrl"]))

      {m, []} = Model.effect_result(m, effect, {:ok, "line one\nline two"})
      assert ExRatatui.textarea_get_value(m.textarea) == "line one\nline two"
      assert m.repaint
    end

    test "a failed editor keeps the input", %{m: m} do
      ExRatatui.textarea_insert_str(m.textarea, "draft")
      {m, []} = Model.effect_result(m, {:edit_input, "draft"}, {:error, {:exit, 1}})
      assert ExRatatui.textarea_get_value(m.textarea) == "draft"
      assert m.notice =~ "status 1"

      {m, []} = Model.effect_result(m, {:edit_input, "draft"}, {:error, :no_terminal})
      assert ExRatatui.textarea_get_value(m.textarea) == "draft"
      assert m.notice =~ "no terminal"
    end
  end

  describe "handle_key/2 in other focuses" do
    test "transcript navigation and expansion", %{m: m} do
      {:noreply, m, []} = Model.handle_key(m, key("tab"))
      {:noreply, m, []} = Model.handle_key(m, key("up"))
      assert m.transcript.selected == 0
      {:noreply, m, []} = Model.handle_key(m, key("enter"))
      assert hd(m.transcript.entries).expanded?
      assert {:noreply, %{focus: :input}, []} = Model.handle_key(m, key("tab"))
      assert {:noreply, %{focus: :input}, []} = Model.handle_key(m, key("esc"))

      {m, []} = Model.effect_result(m, {:prompt, "q"}, {:queued, "q1"})
      assert {:noreply, %{focus: :queue}, []} = Model.handle_key(m, key("tab"))
    end

    test "queue selection and removal", %{m: m} do
      {m, []} = Model.effect_result(m, {:prompt, "one"}, {:queued, "q1"})
      {m, []} = Model.effect_result(m, {:prompt, "two"}, {:queued, "q2"})
      m = %{m | focus: :queue}

      assert {:noreply, _, [{:dequeue, "q1"}]} = Model.handle_key(m, key("delete"))
      {:noreply, m, []} = Model.handle_key(m, key("down"))
      assert {:noreply, _, [{:dequeue, "q2"}]} = Model.handle_key(m, key("backspace"))
      assert {:noreply, %{focus: :input}, []} = Model.handle_key(m, key("esc"))

      {emptied, []} = event(m, :prompt_dequeued, %{prompt_id: "q1", reason: :removed})
      {emptied, []} = event(emptied, :prompt_dequeued, %{prompt_id: "q2", reason: :removed})
      assert emptied.focus == :input
    end

    test "/sessions lists the sessions of the current directory and resumes one", %{m: m} do
      assert {:noreply, _, [{:open_picker, {:project_sessions, "/tmp"}}]} =
               submit(m, "/sessions")

      {picked, []} =
        Model.effect_result(m, {:open_picker, {:project_sessions, "/tmp"}}, [session("s9")])

      assert {picked.focus, picked.picker.kind} == {:picker, :project_sessions}

      assert {:noreply, %{picker: nil, focus: :input}, [{:resume, "s9"}]} =
               Model.handle_key(picked, key("enter"))
    end

    test "picker selection emits resume or fork and closes", %{m: m} do
      picker = Model.open_picker(m, :sessions, [session("s9")])

      assert {:noreply, %{picker: nil, focus: :input}, [{:resume, "s9"}]} =
               Model.handle_key(picker, key("enter"))

      assert {:noreply, %{picker: nil, focus: :input}, []} = Model.handle_key(picker, key("esc"))

      forks = Model.open_picker(m, :messages, [{"user  a", "r1"}, {"user  b", "r2"}])
      {:noreply, forks, []} = Model.handle_key(forks, key("up"))
      assert {:noreply, _, [{:fork, "r1"}]} = Model.handle_key(forks, key("enter"))

      empty = Model.open_picker(m, :messages, [])
      assert {:noreply, %{picker: nil}, []} = Model.handle_key(empty, key("enter"))
    end

    test "reopening the settings picker keeps its tab, filter and cursor", %{m: m} do
      entries = Yach.Settings.list()
      m = Model.open_picker(m, :settings, entries)
      [_first, {tab, _count} | _] = YachTui.Picker.setting_tabs(m.picker)
      m = %{m | picker: %{m.picker | tab: tab, selected: 1}}

      reopened = Model.open_picker(m, :settings, entries)
      assert reopened.picker.tab == tab
      assert reopened.picker.selected == 1

      filtered = %{m | picker: YachTui.Picker.filter(m.picker, "timeout")}
      assert Model.open_picker(filtered, :settings, entries).picker.query == "timeout"
    end

    test "skills picker toggles with space and arms only enabled skills", %{m: m} do
      skills = [
        %Yach.Skill{name: "off", description: "d", enabled: false},
        %Yach.Skill{name: "on", description: "d", enabled: true}
      ]

      {:noreply, picker, []} =
        Model.handle_key(Model.open_picker(m, :skills, {skills, %{}}), key("down"))

      assert {:noreply, _, [{:skill, "on", false}, {:open_picker, :skills}]} =
               Model.handle_key(picker, key(" "))

      disabled = [hd(skills), %{List.last(skills) | enabled: false}]
      {reopened, []} = Model.effect_result(picker, {:open_picker, :skills}, {disabled, %{}})
      assert YachTui.Picker.selected_value(reopened.picker).name == "on"

      {:noreply, refused, []} = Model.handle_key(reopened, key("enter"))
      assert refused.notice == "on is disabled, press space to enable it"
      assert refused.picker.kind == :skills

      {armed, []} = Model.effect_result(reopened, {:open_picker, :skills}, {skills, %{}})

      assert {:noreply, %{picker: nil, focus: :input}, [{:command, "skill", "on"}]} =
               Model.handle_key(armed, key("enter"))

      assert {:noreply, %{picker: nil}, []} = Model.handle_key(picker, key("esc"))
    end
  end

  describe "/panels" do
    test "Enter on an action runs it and returns to the main view", %{m: m} do
      panel = %{
        "name" => "ci",
        "structure" => %{
          "name" => "ci",
          "title" => "CI",
          "fields" => [%{"name" => "status", "label" => "Status", "type" => "text"}],
          "actions" => [
            %{"name" => "retry", "label" => "Retry CI", "tool" => "ci", "arguments" => %{}}
          ]
        },
        "values" => %{"status" => "failed"}
      }

      {:noreply, m, [{:open_picker, :panels} = list]} = submit(m, "/panels")
      {m, []} = Model.effect_result(m, list, {[panel], []})

      {:noreply, m, [{:open_picker, {:panel, "ci"}} = detail]} =
        Model.handle_key(m, key("enter"))

      {m, []} = Model.effect_result(m, detail, [panel])
      {:noreply, m, []} = Model.handle_key(m, key("down"))

      assert {:noreply, %{picker: nil, focus: :input}, [{:run_panel_action, "ci", "retry"}]} =
               Model.handle_key(m, key("enter"))
    end

    test "a rejected panel action shows the reason in the status line", %{m: m} do
      effect = {:run_panel_action, "ci", "retry"}
      {m, []} = Model.effect_result(m, effect, {:error, "action already running"})

      assert m.notice == "action already running"
    end

    test "the panel footer advertises Enter only when there are actions", %{m: m} do
      structure = %{
        "name" => "ci",
        "title" => "CI",
        "fields" => [%{"name" => "status", "label" => "Status", "type" => "text"}]
      }

      panel = %{"name" => "ci", "structure" => structure, "values" => %{}, "updated_by" => nil}
      frame = %Frame{width: 80, height: 24}
      terminal = ExRatatui.init_test_terminal(80, 24)
      detail = Model.open_picker(m, {:panel, "ci"}, [panel])
      :ok = ExRatatui.draw(terminal, View.render(detail, frame))
      screen = ExRatatui.get_buffer_content(terminal)
      assert screen =~ "updated by -  [esc] back"
      refute screen =~ "[enter] run action"

      actions = [%{"name" => "retry", "label" => "Retry CI", "tool" => "ci", "arguments" => %{}}]
      panel = put_in(panel, ["structure", "actions"], actions)
      detail = Model.open_picker(m, {:panel, "ci"}, [panel])
      :ok = ExRatatui.draw(terminal, View.render(detail, frame))
      assert ExRatatui.get_buffer_content(terminal) =~ "[enter] run action"
    end
  end

  describe "runtime commands" do
    test "an unknown command is reported in the status line", %{m: m} do
      error = %Yach.Error.Command.UnknownCommand{name: "nope"}
      {m, []} = Model.effect_result(m, {:command, "nope", ""}, {:error, error})
      assert m.notice == "unknown command /nope"
      assert {^m, []} = Model.effect_result(m, {:command, "tools", ""}, :ok)
    end

    test "/help lists the merged command table in the transcript", %{m: m} do
      pairs = [{"/new", "start a fresh session"}, {"/tools", "list the registered tools"}]
      {m, []} = Model.effect_result(m, :load_commands, pairs)
      {:noreply, m, []} = submit(m, "/help")
      assert %{kind: :notice, text: text} = List.last(m.transcript.entries)
      assert text == "/new  start a fresh session\n/tools  list the registered tools"
    end

    test "ui events render as transcript notices and status-line segments", %{m: m} do
      {m, []} = event(m, :ui_notify, %{text: "read: reads"})
      assert %{kind: :notice, text: "read: reads"} = List.last(m.transcript.entries)

      segment = %{text: "main", color: :green, align: :right, priority: 1}
      {m, []} = event(m, :ui_segment, %{source: "p", key: "branch", segment: segment})
      assert m.segments == %{{"p", "branch"} => segment}
      {m, []} = event(m, :ui_segment, %{source: "p", key: "branch", segment: nil})
      assert m.segments == %{}
    end

    test "an open_url event opens the browser", %{m: m} do
      assert {_m, [{:open_browser, "https://example.com/a"}]} =
               event(m, :ui_open_url, %{url: "https://example.com/a"})
    end

    test "a failed command is reported, a successful one is silent", %{m: m} do
      before = m.transcript.entries
      {m, []} = event(m, :command_finished, %{name: "tools", result: :ok})
      assert m.transcript.entries == before

      error = %Yach.Error.Command.Failed{name: "x", reason: "bad"}
      {m, []} = event(m, :command_finished, %{name: "x", result: {:error, error}})
      assert %{kind: :notice, text: "/x failed: " <> _} = List.last(m.transcript.entries)
    end
  end

  describe "/models" do
    @models [%{spec: "fake:m", name: "M"}, %{spec: "fake:next", name: "Next"}]

    test "opens a picker on the current model, Enter sets the model and updates /new", %{m: m} do
      assert {:noreply, _, [{:open_picker, :models}]} = submit(m, "/models")

      {picked, []} = Model.effect_result(m, {:open_picker, :models}, @models)
      assert {picked.focus, picked.picker.kind} == {:picker, :models}
      assert YachTui.Picker.selected_value(picked.picker) == "fake:m"

      {:noreply, picked, []} = Model.handle_key(picked, key("down"))

      assert {:noreply, %{picker: nil, focus: :input}, [{:set_model, "fake:next"}]} =
               Model.handle_key(picked, key("enter"))

      {set, []} = Model.effect_result(m, {:set_model, "fake:next"}, :ok)
      assert set.model_name == "fake:next"
      assert set.notice == "model set to fake:next"

      assert {:noreply, _, [{:start, [model: "fake:next", cwd: "/tmp", mode: :ask, effort: nil]}]} =
               submit(set, "/new")

      {failed, []} =
        Model.effect_result(m, {:set_model, "x"}, {:error, %SessionNotFound{session_id: "s"}})

      assert failed.notice =~ "s"
    end

    test "/models refresh lists the models again and opens the picker", %{m: m} do
      assert {:noreply, _, [:refresh_models]} = submit(m, "/models refresh")

      {picked, []} = Model.effect_result(m, :refresh_models, @models)
      assert {picked.focus, picked.picker.kind} == {:picker, :models}
    end

    test "typing in the picker filters and backspace clears", %{m: m} do
      {picked, []} = Model.effect_result(m, {:open_picker, :models}, @models)
      {:noreply, picked, []} = Model.handle_key(picked, key("N", ["shift"]))
      {:noreply, picked, []} = Model.handle_key(picked, key("e"))
      assert picked.picker.query == "Ne"
      assert {:noreply, _, [{:set_model, "fake:next"}]} = Model.handle_key(picked, key("enter"))

      {:noreply, picked, []} = Model.handle_key(picked, key("backspace"))
      assert picked.picker.query == "N"
      assert {:noreply, ^picked, []} = Model.handle_key(picked, key("x", ["ctrl"]))
      assert {:noreply, ^picked, []} = Model.handle_key(picked, key("tab"))
    end

    test "a model_changed event updates the status line", %{m: m} do
      {m, []} = event(m, :model_changed, %{model: "fake:next"})
      assert m.model_name == "fake:next"
    end
  end

  defp session(id),
    do: %{id: id, root_session_id: id, model: "fake:m", updated_at: ~U[2026-10-06 10:00:00Z]}

  defp type(m, text), do: ExRatatui.textarea_insert_str(m.textarea, text)

  describe "select dialog" do
    test "space toggles, enter replies with the checked labels in option order", %{m: m} do
      {m, []} = Model.effect_result(m, :attach, attach_result(client_id: "c1"))
      ref = make_ref()

      {m, [{:alert, "Yach", "Pick?"}]} =
        event(m, :ui_request, %{
          request_id: ref,
          client_id: "c1",
          kind: :select,
          prompt: "Pick?",
          source: "core",
          options: [%{label: "A", description: "first"}, %{label: "B", description: nil}],
          multi: true
        })

      {:noreply, m, []} = Model.handle_key(m, key("down"))
      {:noreply, m, []} = Model.handle_key(m, key(" "))
      {:noreply, m, []} = Model.handle_key(m, key("up"))
      {:noreply, m, []} = Model.handle_key(m, key(" "))
      {:noreply, m, [{:ui_reply, ^ref, {:ok, ["A", "B"]}}]} = Model.handle_key(m, key("enter"))
      assert m.dialogs == []
    end
  end

  describe "viewing a teammate" do
    setup %{m: m} do
      {m, []} = Model.effect_result(m, :attach, attach_result(client_id: "c1"))

      view = %{
        info: %{id: "mate-1", model: "fake:m", cwd: "/tmp", handle: "engineer-1"},
        status: :idle,
        history: [row("t1", Message.user("task"))],
        queue: [],
        segments: %{},
        widgets: %{}
      }

      {viewing, []} = Model.effect_result(m, {:view, "mate-1"}, view)
      %{viewing: viewing}
    end

    test "root events only open asks, the teammate's update the transcript", %{viewing: m} do
      assert {m.root_id, m.session_id, m.client_id} == {"session-1", "mate-1", "c1"}
      assert [%{kind: :user, text: "task"}] = m.transcript.entries

      {m, []} = event(m, :message, %{message: row("u2", Message.user("root work"))})
      assert [%{text: "task"}] = m.transcript.entries

      {m, []} = event(m, "mate-1", :message, %{message: row("t2", Message.user("more"))})
      assert [%{text: "task"}, %{text: "more"}] = m.transcript.entries

      ref = make_ref()

      request = %{
        request_id: ref,
        client_id: "c1",
        kind: :confirm,
        prompt: "Delete it?",
        source: "core",
        agent: "engineer-1"
      }

      {m, [{:alert, "Yach", "Delete it?"}]} = event(m, :ui_request, request)
      assert [%{prompt: "[engineer-1] Delete it?"}] = m.dialogs
      assert {:noreply, m, [{:ui_reply, ^ref, {:ok, true}}]} = Model.handle_key(m, key("y"))
      assert m.dialogs == []
    end

    test "a root restart re-attaches, a teammate restart reloads the view", %{viewing: m} do
      assert {_m, [:attach]} = event(m, :session_started, %{recovered: true})
      assert {_m, [{:view, "mate-1"}]} = event(m, "mate-1", :session_started, %{recovered: true})
    end

    test "Ctrl-B returns to the root and does nothing on the root", %{m: m, viewing: viewing} do
      assert {:noreply, _m, []} = Model.handle_key(m, key("b", ["ctrl"]))

      assert {:noreply, viewing, [{:view, "session-1"}]} =
               Model.handle_key(viewing, key("b", ["ctrl"]))

      {back, []} = Model.effect_result(viewing, {:view, "session-1"}, attach_result())
      assert {back.session_id, back.client_id} == {"session-1", "c1"}
      assert [%{kind: :user, text: "hi"}] = back.transcript.entries
    end

    test "the status line shows the breadcrumb only while viewing", %{m: m, viewing: viewing} do
      texts = &Enum.map(YachTui.StatusLine.items(&1), fn item -> item.text end)
      assert "root › engineer-1" in texts.(viewing)
      refute Enum.any?(texts.(m), &String.starts_with?(&1, "root ›"))
    end

    test "a stopped teammate is resumed and kept in view", %{viewing: m} do
      gone = {:error, %SessionNotFound{session_id: "mate-1"}}
      {m, [{:resume_view, "mate-1"}]} = Model.effect_result(m, {:prompt, "x"}, gone)
      assert m.notice == "teammate stopped, resuming"

      assert {m, [{:view, "mate-1"}]} =
               Model.effect_result(m, {:resume_view, "mate-1"}, {:ok, "mate-1"})

      assert {m.root_id, m.session_id} == {"session-1", "mate-1"}

      {failed, []} = Model.effect_result(m, {:resume_view, "mate-1"}, gone)
      assert failed.notice =~ "mate-1"
    end

    test "an attach that falls back to the root views the root", %{viewing: m} do
      {m, []} =
        Model.effect_result(m, :attach, attach_result(session_id: "session-1", client_id: "c2"))

      assert {m.session_id, m.client_id, m.handle} == {"session-1", "c2", nil}
      assert m.notice == "teammate unavailable, viewing the root"
    end

    test "switching to another session makes it the root", %{viewing: m} do
      {m, [:attach]} = Model.effect_result(m, {:switch, "s2"}, :ok)
      assert {m.root_id, m.session_id} == {"s2", "s2"}
    end
  end

  describe "agents picker" do
    setup do
      member = fn handle, id, status ->
        %{
          handle: handle,
          session_id: id,
          agent: "engineer",
          color: nil,
          parent: :root,
          status: status,
          usage: %{cost: 0.0123, input_tokens: 10, output_tokens: 5}
        }
      end

      %{
        roster: [
          member.("engineer-1", "mate-1", :idle),
          member.("engineer-2", "mate-2", :stopped)
        ],
        member: member
      }
    end

    test "views an agent from the picker", %{m: m, roster: roster} do
      assert {:noreply, _m, [{:open_picker, :agents}]} = submit(m, "/agents")
      {picked, []} = Model.effect_result(m, {:open_picker, :agents}, roster)
      assert {picked.focus, picked.picker.kind} == {:picker, :agents}

      assert Enum.map(picked.picker.items, &Picker.plain(elem(&1, 0))) == [
               "root",
               "idle / finished (2)",
               "engineer-1 (engineer) idle $0.0123",
               "engineer-2 (engineer) stopped $0.0123"
             ]

      assert {:noreply, root, [{:view, "session-1"}]} = Model.handle_key(picked, key("enter"))
      assert {root.picker, root.focus} == {nil, :input}

      {:noreply, picked, []} = Model.handle_key(picked, key("down"))
      assert {:noreply, _m, [{:view, "mate-1"}]} = Model.handle_key(picked, key("enter"))

      {:noreply, picked, []} = Model.handle_key(picked, key("down"))
      assert {:noreply, _m, [{:resume_view, "mate-2"}]} = Model.handle_key(picked, key("enter"))
    end

    test "the stop key stops a member and refreshes, never the root", %{
      m: m,
      roster: roster,
      member: member
    } do
      {picked, []} = Model.effect_result(m, {:open_picker, :agents}, roster)
      assert {:noreply, ^picked, []} = Model.handle_key(picked, key("x", ["ctrl"]))

      {:noreply, picked, []} = Model.handle_key(picked, key("down"))

      assert {:noreply, picked, [{:stop_agent, "engineer-1"}, {:open_picker, :agents}]} =
               Model.handle_key(picked, key("x", ["ctrl"]))

      {picked, []} = Model.effect_result(picked, {:stop_agent, "engineer-1"}, :ok)
      refreshed = [member.("engineer-1", "mate-1", :stopped) | tl(roster)]
      {picked, []} = Model.effect_result(picked, {:open_picker, :agents}, refreshed)
      assert picked.picker.selected == 2

      assert Picker.plain(elem(Enum.at(picked.picker.items, 2), 0)) =~
               "engineer-1 (engineer) stopped"

      {failed, []} = Model.effect_result(picked, {:stop_agent, "engineer-9"}, {:error, :unknown})
      assert failed.notice == "no agent engineer-9 in this team"

      {failed, []} = Model.effect_result(picked, {:stop_agent, "engineer-1"}, {:error, :timeout})
      assert failed.notice == ":timeout"
    end

    test "Ctrl-O opens the picker and Esc returns to the typed text", %{m: m, roster: roster} do
      type(m, "half a prompt")
      assert {:noreply, m, [{:open_picker, :agents}]} = Model.handle_key(m, key("o", ["ctrl"]))
      {m, []} = Model.effect_result(m, {:open_picker, :agents}, roster)
      {:noreply, m, []} = Model.handle_key(m, key("esc"))
      assert m.focus == :input
      assert ExRatatui.textarea_get_value(m.textarea) == "half a prompt"
    end

    test "/new still starts and warns about the agents it leaves running", %{m: m} do
      lines = ["engineer-1 idle $-", "engineer-2 generating $-"]
      {m, []} = event(m, :ui_widget, %{source: "core", key: "agents", lines: lines})
      assert {:noreply, m, [{:start, _opts}]} = submit(m, "/new")
      {m, [{:switch, "s2"}]} = Model.effect_result(m, {:start, []}, {:ok, "s2"})
      {switched, [:attach]} = Model.effect_result(m, {:switch, "s2"}, :ok)
      assert switched.notice == "switched to s2"
      {attached, _effects} = Model.effect_result(switched, :attach, attach_result())

      assert List.last(attached.transcript.entries).text ==
               "2 agents still running in the previous team; " <>
                 "their questions will fail until you return"

      {again, _effects} = Model.effect_result(attached, :attach, attach_result())
      assert [%{text: "hi"}] = again.transcript.entries
    end

    test "the running count follows the root while a teammate is viewed", %{m: m} do
      widgets = %{{"core", "agents"} => ["engineer-1 idle $-"]}
      {m, []} = Model.effect_result(m, :attach, attach_result(widgets: widgets))
      mate = %{id: "mate-1", model: "fake:m", cwd: "/tmp", handle: "engineer-1"}
      {m, []} = Model.effect_result(m, {:view, "mate-1"}, attach_result(info: mate))
      {left, [:attach]} = Model.effect_result(m, {:switch, "s2"}, :ok)
      {left, _effects} = Model.effect_result(left, :attach, attach_result())
      assert List.last(left.transcript.entries).text =~ "1 agent still running"

      {m, []} = event(m, :ui_widget, %{source: "core", key: "agents", lines: nil})
      assert m.widgets == %{}
      {left, [:attach]} = Model.effect_result(m, {:switch, "s2"}, :ok)
      {left, _effects} = Model.effect_result(left, :attach, attach_result())
      assert [%{text: "hi"}] = left.transcript.entries
    end
  end

  describe "agents view" do
    setup %{m: m} do
      member = fn handle, id, status ->
        %{
          handle: handle,
          session_id: id,
          agent: "engineer",
          color: nil,
          parent: :root,
          status: status
        }
      end

      loaded = fn member ->
        %{
          member: member,
          status: member.status,
          history: [row("#{member.session_id}-u1", Message.user("task"))],
          textarea: ExRatatui.textarea_new()
        }
      end

      mate = member.("engineer-1", "mate-1", :idle)
      {m, [{:watch_agents, [^mate]}]} = Model.effect_result(m, :agents_view, [mate])
      {m, []} = Model.effect_result(m, {:watch_agents, [mate]}, [loaded.(mate)])
      %{grid: m, member: member, loaded: loaded}
    end

    test "/agents-view opens only when an agent is live", %{m: m, member: member} do
      assert {:noreply, m, [:agents_view]} = submit(m, "/agents-view")
      stopped = [member.("engineer-2", "mate-2", :stopped)]
      {m, []} = Model.effect_result(m, :agents_view, stopped)
      assert {m.agents_view, m.focus, m.notice} == {nil, :input, "no agents running"}
    end

    test "a tile shows its agent's events and Enter prompts that agent", %{grid: m} do
      assert m.focus == :agents_view
      assert [%{handle: "engineer-1", transcript: t}] = m.agents_view.tiles
      assert [%{text: "task"}] = t.entries

      {m, []} = event(m, "mate-1", :message, %{message: row("t2", Message.user("more"))})
      assert [%{text: "task"}, %{text: "more"}] = hd(m.agents_view.tiles).transcript.entries
      assert [%{text: "hi"}] = m.transcript.entries

      Enum.each(String.graphemes("go"), &Model.handle_key(m, key(&1)))
      assert {:noreply, m, [{:prompt_agent, "mate-1", "go"}]} = Model.handle_key(m, key("enter"))
      assert ExRatatui.textarea_get_value(hd(m.agents_view.tiles).textarea) == ""

      busy = {:error, %SessionBusy{}}
      {m, []} = Model.effect_result(m, {:prompt_agent, "mate-1", "go"}, busy)
      assert m.notice == "queue full"
      assert ExRatatui.textarea_get_value(hd(m.agents_view.tiles).textarea) == "go"
    end

    test "the team widget refreshes the tiles from the roster", %{
      grid: m,
      member: member,
      loaded: loaded
    } do
      lines = ["engineer-1 idle $-", "engineer-3 generating $-"]

      assert {m, [:agents_view]} =
               event(m, :ui_widget, %{source: "core", key: "agents", lines: lines})

      new = member.("engineer-3", "mate-3", :generating)
      roster = [member.("engineer-1", "mate-1", :stopped), new]

      assert {m, [{:unwatch_agents, ["mate-1"]}, {:watch_agents, [^new]}]} =
               Model.effect_result(m, :agents_view, roster)

      {m, []} = Model.effect_result(m, {:watch_agents, [new]}, [loaded.(new)])
      assert [%{handle: "engineer-3", status: :generating}] = m.agents_view.tiles

      {m, [{:unwatch_agents, ["mate-3"]}]} = Model.effect_result(m, :agents_view, [])
      assert {m.agents_view, m.focus} == {nil, :input}
    end

    test "the grid draws each tile's handle, status and transcript", %{
      grid: m,
      member: member,
      loaded: loaded
    } do
      other = member.("engineer-2", "mate-2", :running_tools)
      {m, []} = Model.effect_result(m, {:watch_agents, [other]}, [loaded.(other)])
      terminal = ExRatatui.init_test_terminal(80, 24)

      :ok =
        ExRatatui.draw(terminal, YachTui.View.render(m, %ExRatatui.Frame{width: 80, height: 24}))

      screen = ExRatatui.get_buffer_content(terminal)

      assert screen =~ "engineer-1  idle"
      assert screen =~ "engineer-2  running tools"
      assert screen =~ "task"
      assert screen =~ "[esc] close"
    end

    test "Esc closes the grid and unwatches its agents", %{grid: m} do
      assert {:noreply, m, [{:unwatch_agents, ["mate-1"]}]} = Model.handle_key(m, key("esc"))
      assert {m.agents_view, m.focus} == {nil, :input}
    end
  end

  describe "diff panel" do
    @files [
      %{path: "a.ex", added: 20, removed: 10, lines: Enum.map(1..30, &"+line #{&1}")}
    ]

    test "the root's diff docks beside the transcript and leaves with the changes", %{m: m} do
      assert m.transcript.width == 79

      {m, []} = event(m, :vcs_changed, %{vcs: %Yach.VCS{files: @files}})
      assert m.diff == @files
      # Of the 80 columns the panel takes 32 and the scrollbar 1.
      assert m.transcript.width == 47

      {m, []} = event(m, :vcs_changed, %{vcs: %Yach.VCS{}})
      assert m.transcript.width == 79
    end

    test "attach loads the root's diff and a teammate view keeps following it", %{m: m} do
      {m, []} = Model.effect_result(m, :attach, attach_result(vcs: %Yach.VCS{files: @files}))
      assert m.diff == @files

      mate = %{m | session_id: "mate"}
      {mate, []} = event(mate, "session-1", :vcs_changed, %{vcs: %Yach.VCS{}})
      assert mate.diff == []
    end

    test "the panel follows its side and hides when off or the terminal is narrow", %{m: m} do
      m = with_diff(m)
      assert m.transcript.viewport == 20

      top = Model.resize(%{m | diff_side: :top}, 80, 24)
      assert {top.transcript.width, top.transcript.viewport} == {79, 12}

      assert Model.resize(%{m | diff_side: nil}, 80, 24).transcript.width == 79
      assert Model.resize(m, 79, 24).transcript.width == 78
    end

    test "tab reaches the panel after the transcript and the arrows scroll it", %{m: m} do
      m = with_diff(m)
      {:noreply, m, []} = Model.handle_key(m, key("tab"))
      {:noreply, m, []} = Model.handle_key(m, key("tab"))
      assert m.focus == :diff

      {:noreply, m, []} = Model.handle_key(m, key("down"))
      assert m.diff_scroll == 1
      {:noreply, m, []} = Model.handle_key(m, key("up"))
      {:noreply, m, []} = Model.handle_key(m, key("up"))
      assert m.diff_scroll == 0

      # 31 rows in the 18 the block shows leave 13 to scroll.
      {:noreply, m, []} = Model.handle_key(m, key("page_down"))
      assert m.diff_scroll == 13

      assert {:noreply, %{focus: :input}, []} = Model.handle_key(m, key("tab"))
      assert {:noreply, %{focus: :input}, []} = Model.handle_key(m, key("esc"))
    end

    test "focus leaves the panel when it hides", %{m: m} do
      m = %{with_diff(m) | focus: :diff}
      {m, []} = event(m, :vcs_changed, %{vcs: %Yach.VCS{}})
      assert m.focus == :input
    end

    test "the wheel scrolls the panel under the pointer", %{m: m} do
      m = with_diff(m)
      assert {%{diff_scroll: 3}, []} = Model.handle_mouse(m, mouse("scroll_down", "", 70, 5))
      assert {%{diff_scroll: 0}, []} = Model.handle_mouse(m, mouse("scroll_down", "", 10, 5))
    end

    test "with the panel on top the scrollbar column starts below it", %{m: m} do
      m = Model.resize(%{with_diff(m) | diff_side: :top}, 80, 24)
      t = Transcript.from_history([], 79, m.transcript.viewport, true)
      m = %{m | transcript: Enum.reduce(1..20, t, &Transcript.notice(&2, "notice #{&1}"))}
      bottom = m.transcript.scroll
      assert bottom > 0

      {top, []} = Model.handle_mouse(m, mouse("down", "left", 79, 8))
      assert top.transcript.scroll == 0
      {m, []} = Model.handle_mouse(top, mouse("down", "left", 79, 19))
      assert m.transcript.scroll == bottom
    end

    test "/diff toggles the setting", %{m: m} do
      assert {:noreply, _m, [{:cycle_setting, "tui.diff_panel"}]} = submit(m, "/diff")
    end

    defp with_diff(m) do
      {m, []} = event(%{m | diff_side: :right}, :vcs_changed, %{vcs: %Yach.VCS{files: @files}})
      m
    end
  end

  defp typed(m, text) do
    text
    |> String.graphemes()
    |> Enum.reduce(m, fn char, m ->
      {:noreply, m, effects} = Model.handle_key(m, key(char))

      Enum.reduce(effects, m, fn :load_commands, m ->
        {m, []} = Model.effect_result(m, :load_commands, @commands)
        m
      end)
    end)
  end

  defp submit(m, text) do
    ExRatatui.textarea_set_value(m.textarea, text)
    Model.handle_key(m, key("enter"))
  end

  defp event(m, type, data),
    do: Model.apply_event(m, %Yach.Event{session_id: "session-1", type: type, data: data})

  defp event(m, session_id, type, data),
    do: Model.apply_event(m, %Yach.Event{session_id: session_id, type: type, data: data})

  defp attach_result(overrides \\ []) do
    Map.merge(
      %{
        info: %{id: "session-1", root_session_id: "session-1", model: "fake:m", cwd: "/tmp"},
        status: :idle,
        history: [row("u1", Message.user("hi"))],
        queue: []
      },
      Map.new(overrides)
    )
  end

  defp row(id, message), do: %Yach.Store.Message{id: id, message: message}

  defp key(code, modifiers \\ []), do: %Key{code: code, kind: "press", modifiers: modifiers}
end
