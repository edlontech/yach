defmodule YachTui.PopupCommandsTest do
  use YachTui.SessionCase, async: false

  alias ExRatatui.Event.Key
  alias ExRatatui.Runtime
  alias Yach.Session
  alias Yach.Session.Jobs
  alias YachTui.Picker

  @tag :tmp_dir
  test "/skill opens a filterable popup and Enter arms the selected skill", %{tmp_dir: cwd} do
    dir = Path.join(cwd, ".yach/skills/popup-test")
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "SKILL.md"),
      "---\nname: popup-test\ndescription: Popup test instructions\n---\nUse these instructions.\n"
    )

    :ok = Yach.ProjectTrust.grant(cwd)
    {id, pid} = start_app(cwd: cwd)
    before = state(pid).transcript.entries

    submit(pid, "/skill")
    assert_screen(pid, "select skill")
    for char <- String.graphemes("popup-test"), do: press(pid, char)
    assert_screen(pid, "Popup test instructions")
    assert state(pid).transcript.entries == before

    press(pid, "enter")

    assert_receive %Yach.Event{
                     type: :ui_notify,
                     data: %{text: "armed skill popup-test for the next prompt"}
                   },
                   1_000

    assert_receive %Yach.Event{type: :command_finished, data: %{name: "skill", result: :ok}},
                   1_000

    assert state(pid).picker == nil
    assert state(pid).focus == :input
    assert Session.history(id) == []
  end

  @tag :tmp_dir
  test "/tools lists the session's tools in a filterable popup", %{tmp_dir: cwd} do
    {_id, pid} = start_app(cwd: cwd)
    before = state(pid)
    submit(pid, "/tools")
    assert_screen(pid, "tools (")
    assert state(pid).picker.kind == :tools
    assert state(pid).transcript.entries == before.transcript.entries

    for char <- String.graphemes("bash"), do: press(pid, char)
    assert_screen(pid, "bash")
    assert Picker.selected_value(state(pid).picker).name == "bash"

    press(pid, "enter")
    assert state(pid).picker == nil
    assert state(pid).focus == :input
    assert state(pid).transcript.entries == before.transcript.entries
  end

  @tag :tmp_dir
  test "/mcp shows server details in a popup without adding transcript output", %{tmp_dir: cwd} do
    {_id, pid} = start_app(cwd: cwd)
    before = state(pid)
    submit(pid, "/mcp")
    assert_screen(pid, "MCP servers")
    assert state(pid).picker.kind == :mcp
    assert state(pid).transcript.entries == before.transcript.entries

    press(pid, "esc")
    assert state(pid).picker == nil
    assert state(pid).focus == :input
    assert state(pid).transcript.entries == before.transcript.entries

    servers = [
      %{
        id: "docs",
        scope: :project,
        status: :failed,
        enabled: true,
        tool_count: 3,
        disabled_count: 1,
        lifecycle: :keep_alive,
        reason: "unavailable",
        warnings: ["missing tool"]
      }
    ]

    {model, []} = YachTui.Model.effect_result(before, {:open_picker, :mcp}, servers)
    screen = draw(model)
    assert screen =~ "\u2716 docs  project  failed  3 tools (1 off)  keep-alive  unavailable"
    assert screen =~ "\u26a0 missing tool"
    assert screen =~ "[enter] tools [space] on/off [^k] always on"
    assert screen =~ "[^r] reconnect [^f] refresh [^l] auth"

    assert {:noreply, ^model, [{:mcp_server, "docs", false}, {:open_picker, :mcp}]} =
             YachTui.Model.handle_key(model, %Key{code: " ", kind: "press"})

    off = [%{hd(servers) | enabled: false, reason: nil, warnings: []}]
    {off_model, []} = YachTui.Model.effect_result(model, {:open_picker, :mcp}, off)
    assert draw(off_model) =~ "\u2298 docs  project  disabled  3 tools"

    assert {:noreply, _, [{:mcp_server, "docs", true}, {:open_picker, :mcp}]} =
             YachTui.Model.handle_key(off_model, %Key{code: " ", kind: "press"})

    assert {:noreply, ^model, [{:command, "mcp", "reconnect docs"}, {:open_picker, :mcp}]} =
             YachTui.Model.handle_key(model, %Key{code: "r", kind: "press", modifiers: ["ctrl"]})

    assert {:noreply, ^model, [{:command, "mcp", "refresh docs"}, {:open_picker, :mcp}]} =
             YachTui.Model.handle_key(model, %Key{code: "f", kind: "press", modifiers: ["ctrl"]})

    assert {:noreply, ^model, [{:open_picker, {:mcp_tools, "docs"}}]} =
             YachTui.Model.handle_key(model, %Key{code: "enter", kind: "press"})

    tools = [
      %{name: "delete", description: "Deletes a doc", enabled: false},
      %{name: "search", description: "Searches docs", enabled: true}
    ]

    {model, []} = YachTui.Model.effect_result(model, {:open_picker, {:mcp_tools, "docs"}}, tools)
    screen = draw(model)
    assert screen =~ "docs tools (1/2 on)"
    assert screen =~ "[ ] delete  Deletes a doc"
    assert screen =~ "[x] search  Searches docs"

    assert {:noreply, model, [{:mcp_tool, "docs", "delete", true}]} =
             YachTui.Model.handle_key(model, %Key{code: " ", kind: "press"})

    assert draw(model) =~ "[x] delete"

    assert {:noreply, ^model, [{:open_picker, :mcp}]} =
             YachTui.Model.handle_key(model, %Key{code: "esc", kind: "press"})

    ExRatatui.textarea_set_value(before.textarea, "/mcp reconnect docs")

    assert {:noreply, _, [{:command, "mcp", "reconnect docs"}]} =
             YachTui.Model.handle_key(before, %Key{code: "enter", kind: "press"})
  end

  @tag :tmp_dir
  test "ctrl+l in /mcp signs in, steps up or signs out by the server's auth state", %{
    tmp_dir: cwd
  } do
    {_id, pid} = start_app(cwd: cwd)

    row = %{
      id: "linear",
      scope: :global,
      status: :stopped,
      enabled: true,
      tool_count: 0,
      disabled_count: 0,
      lifecycle: :lazy,
      reason: nil,
      warnings: [],
      auth: :signed_out
    }

    ctrl_l = %Key{code: "l", kind: "press", modifiers: ["ctrl"]}

    picker = fn rows ->
      elem(YachTui.Model.effect_result(state(pid), {:open_picker, :mcp}, rows), 0)
    end

    model = picker.([row])
    screen = draw(model)
    assert screen =~ "│[enter] tools [space] on/off [^k] always on "
    assert screen =~ "└[^r] reconnect [^f] refresh [^l] auth─"

    assert {:noreply, _, [{:command, "mcp", "login linear"}, {:open_picker, :mcp}]} =
             YachTui.Model.handle_key(model, ctrl_l)

    assert {:noreply, _, [{:command, "mcp", "login linear"}, {:open_picker, :mcp}]} =
             YachTui.Model.handle_key(
               picker.([%{row | auth: :signed_in, status: :needs_auth}]),
               ctrl_l
             )

    assert {:noreply, _, [{:command, "mcp", "logout linear"}, {:open_picker, :mcp}]} =
             YachTui.Model.handle_key(
               picker.([%{row | auth: :signed_in, status: :ready}]),
               ctrl_l
             )

    assert {:noreply, _, []} = YachTui.Model.handle_key(picker.([%{row | auth: nil}]), ctrl_l)
  end

  @tag :tmp_dir
  test "ctrl+k in /mcp switches a server between on demand and always on", %{tmp_dir: cwd} do
    {_id, pid} = start_app(cwd: cwd)

    row = %{
      id: "docs",
      scope: :global,
      status: :stopped,
      enabled: true,
      tool_count: 0,
      disabled_count: 0,
      lifecycle: :lazy,
      reason: nil,
      warnings: [],
      auth: nil
    }

    ctrl_k = %Key{code: "k", kind: "press", modifiers: ["ctrl"]}

    picker = fn rows ->
      elem(YachTui.Model.effect_result(state(pid), {:open_picker, :mcp}, rows), 0)
    end

    assert {:noreply, _, [{:mcp_lifecycle, "docs", :keep_alive}, {:open_picker, :mcp}]} =
             YachTui.Model.handle_key(picker.([row]), ctrl_k)

    assert {:noreply, _, [{:mcp_lifecycle, "docs", :lazy}, {:open_picker, :mcp}]} =
             YachTui.Model.handle_key(picker.([%{row | lifecycle: :keep_alive}]), ctrl_k)
  end

  @tag :tmp_dir
  test "/agents views, returns from and stops a teammate; /new warns about it", %{
    tmp_dir: cwd
  } do
    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      response(model, messages, "ok")
    end)

    File.mkdir_p!(Path.join(cwd, ".yach/agents"))

    File.write!(
      Path.join(cwd, ".yach/agents/engineer.md"),
      "---\nname: engineer\ndescription: Builds things\n---\nYou are an engineer.\n"
    )

    :ok = Yach.ProjectTrust.grant(cwd)
    {root, pid} = start_app(cwd: cwd)
    {:ok, "engineer-1"} = Yach.Team.spawn(root, "engineer", "work")
    eventually(fn -> match?([%{status: :idle}], Yach.Team.roster(root)) end)
    mate = Enum.find_value(Yach.Team.roster(root), & &1.session_id)

    submit(pid, "/agents")
    assert_screen(pid, "team agents")
    assert_screen(pid, ~r/engineer-1 \(engineer\) \w+ \$/)
    press(pid, "down")
    press(pid, "enter")
    assert_screen(pid, "root › engineer-1")
    assert state(pid).session_id == mate

    press(pid, "o", ["ctrl"])
    assert_screen(pid, "[enter] view  [ctrl+x] stop")
    press(pid, "enter")
    eventually(fn -> state(pid).session_id == root end)
    assert state(pid).root_id == root

    submit(pid, "/new")

    eventually(fn ->
      Enum.any?(state(pid).transcript.entries, &(&1.text =~ "1 agent still running"))
    end)

    new = state(pid).root_id
    on_exit(fn -> Yach.Sessions.stop(new) end)
    assert new != root
  end

  @tag :tmp_dir
  test "the stop key in /agents stops the member and refreshes the list", %{tmp_dir: cwd} do
    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      response(model, messages, "ok")
    end)

    File.mkdir_p!(Path.join(cwd, ".yach/agents"))

    File.write!(
      Path.join(cwd, ".yach/agents/engineer.md"),
      "---\nname: engineer\ndescription: Builds things\n---\nYou are an engineer.\n"
    )

    :ok = Yach.ProjectTrust.grant(cwd)
    {root, pid} = start_app(cwd: cwd)
    {:ok, "engineer-1"} = Yach.Team.spawn(root, "engineer", "work")
    eventually(fn -> match?([%{status: :idle}], Yach.Team.roster(root)) end)

    press(pid, "o", ["ctrl"])
    assert_screen(pid, "engineer-1 (engineer)")
    press(pid, "down")
    press(pid, "x", ["ctrl"])
    assert_screen(pid, "engineer-1 (engineer) stopped")
    assert state(pid).picker.selected == 2
    assert [%{status: :stopped}] = Yach.Team.roster(root)
  end

  @tag :tmp_dir
  test "/jobs lists jobs, shows a job's output and kills it", %{tmp_dir: cwd} do
    {id, pid} = start_app(cwd: cwd)
    context = %{session_id: id, server: self(), cwd: cwd, tool_call_id: "call"}
    {:ok, "j1"} = Jobs.start_shell(context, "echo first; echo second; sleep 30")

    eventually(fn ->
      match?({:ok, %{output: "first\nsecond\n"}}, Jobs.output(id, "j1"))
    end)

    submit(pid, "/jobs")
    assert_screen(pid, "background jobs (1)")
    assert_screen(pid, "j1  running")

    press(pid, "enter")
    assert_screen(pid, "second")
    assert state(pid).picker.kind == :job_output
    assert state(pid).picker.selected == 1

    press(pid, "esc")
    assert_screen(pid, "background jobs (1)")
    press(pid, "x", ["ctrl"])
    assert_screen(pid, "j1  killed")
    assert [%{status: :killed}] = Session.jobs(id)
  end

  @tag :tmp_dir
  test "/panels activates a structure, opens its popup and deactivates it", %{tmp_dir: cwd} do
    :ok = Yach.ProjectTrust.grant(cwd)

    {:ok, structure} =
      Yach.Panel.structure(%{
        "name" => "test-board",
        "title" => "Test board",
        "instruction" => "Keep tests here.",
        "fields" => [
          %{"name" => "suite", "type" => "status"},
          %{"name" => "failing", "type" => "list"}
        ]
      })

    :ok = Yach.Panels.define(cwd, :project, structure)
    {id, pid} = start_app(cwd: cwd)

    submit(pid, "/panels")
    assert_screen(pid, "panels")
    assert_screen(pid, "Test board  test-board  project")

    press(pid, "enter")
    assert_screen(pid, "╭ Test board ")
    assert_screen(pid, "│suite - · failing -")
    assert [%{"name" => "test-board"}] = Session.panels(id)

    {:ok, _} =
      GenServer.call(
        Yach.Session.Registry.whereis({:server, id}),
        {:panel,
         %{
           "action" => "set",
           "name" => "test-board",
           "values" => %{"suite" => "ok", "failing" => ["a_test", "b_test"]}
         }, "root"}
      )

    assert_screen(pid, "suite ok · failing (2)")

    submit(pid, "/panels")
    assert_screen(pid, "Test board  test-board  updated by root")
    press(pid, "enter")
    assert state(pid).picker.kind == :panel
    assert_screen(pid, "suite: ok")
    assert_screen(pid, "  a_test")
    assert_screen(pid, "  b_test")
    assert_screen(pid, "updated by root")

    press(pid, "esc")
    assert state(pid).picker.kind == :panels
    press(pid, "x", ["ctrl"])
    eventually(fn -> Session.panels(id) == [] end)
    eventually(fn -> not Map.has_key?(state(pid).widgets, {"core", "panel:test-board"}) end)
    assert state(pid).picker.kind == :panels
    assert Picker.selected_value(state(pid).picker) == {:structure, "test-board"}
  end

  @tag :tmp_dir
  test "/panels confirms deletion of a saved structure without deactivating its board",
       %{tmp_dir: cwd} do
    :ok = Yach.ProjectTrust.grant(cwd)

    {:ok, structure} =
      Yach.Panel.structure(%{
        "name" => "test-board",
        "title" => "Test board",
        "fields" => [%{"name" => "suite", "type" => "status"}]
      })

    :ok = Yach.Panels.define(cwd, :project, structure)
    {id, pid} = start_app(cwd: cwd)
    assert {:ok, _} = Session.activate_panel(id, "test-board")
    [active] = Session.panels(id)

    submit(pid, "/panels")
    assert_screen(pid, "Test board  test-board  project")
    press(pid, "delete")
    press(pid, "down")
    press(pid, "delete")
    assert_screen(pid, "Delete the project structure test-board?")
    press(pid, "esc")
    eventually(fn -> state(pid).dialogs == [] end)
    assert {:ok, _} = Yach.Panels.fetch(cwd, "test-board")

    press(pid, "delete")
    assert_screen(pid, "Delete the project structure test-board?")
    press(pid, "y")
    eventually(fn -> Yach.Panels.fetch(cwd, "test-board") == :error end)
    assert [^active] = Session.panels(id)

    press(pid, "esc")
    submit(pid, "/panels")
    assert_screen(pid, "Test board  test-board  updated by -")
    assert [{_, {:active, ^active}}] = state(pid).picker.items
  end

  @tag :tmp_dir
  test "/panels does not offer deletion for a plugin structure", %{tmp_dir: cwd} do
    {_id, pid} = start_app(cwd: cwd)
    plugin = %{scope: :plugin, structure: %{"name" => "ci/build", "title" => "Build"}}

    {model, []} =
      YachTui.Model.effect_result(state(pid), {:open_picker, :panels}, {[], [plugin]})

    assert {:noreply, ^model, []} =
             YachTui.Model.handle_key(model, %Key{code: "delete", kind: "press"})
  end

  @tag :tmp_dir
  test "/plugins lists plugins, stops and starts them, and shows what one provides",
       %{tmp_dir: cwd} do
    {_id, pid} = start_app(cwd: cwd)
    before = state(pid)
    submit(pid, "/plugins")
    assert_screen(pid, "no plugins declared")
    assert state(pid).picker.kind == :plugins
    assert state(pid).transcript.entries == before.transcript.entries
    press(pid, "esc")

    notes = %{
      id: "notes",
      scope: :global,
      status: :ready,
      reason: nil,
      artifact: "/artifact",
      disable_hooks: ["slow"],
      manifest: %{
        "tools" => [%{"name" => "note_add", "description" => "Adds a note"}],
        "commands" => [%{"name" => "notes", "description" => "Lists notes"}],
        "hooks" => [
          %{"id" => "guard", "event" => "before_tool_call", "timeout" => 5000},
          %{"id" => "slow", "event" => "before_compact", "timeout" => 5000}
        ],
        "listeners" => [%{"id" => "log", "event" => "turn_finished", "timeout" => 5000}],
        "skills" => ["skills"],
        "agents" => []
      }
    }

    broken = %{notes | id: "broken", scope: :project, status: :failed, reason: "boom"}
    broken = %{broken | manifest: nil, artifact: nil, disable_hooks: []}

    {model, []} = YachTui.Model.effect_result(before, {:open_picker, :plugins}, [notes, broken])
    screen = draw(model)
    assert screen =~ "\u25cf notes  global  ready  tools: 1  commands: 1  hooks: 2  listeners: 1"
    assert screen =~ "\u2716 broken  project  failed  boom"
    assert screen =~ "[enter] details  [space] stop/start  [^r] restart"

    assert {:noreply, ^model, [{:command, "plugins", "stop notes"}, {:open_picker, :plugins}]} =
             YachTui.Model.handle_key(model, %Key{code: " ", kind: "press"})

    assert {:noreply, ^model, [{:command, "plugins", "restart notes"}, {:open_picker, :plugins}]} =
             YachTui.Model.handle_key(model, %Key{code: "r", kind: "press", modifiers: ["ctrl"]})

    stopped = [%{notes | status: :stopped}]
    {off, []} = YachTui.Model.effect_result(model, {:open_picker, :plugins}, stopped)
    assert draw(off) =~ "\u2298 notes  global  stopped"

    assert {:noreply, ^off, [{:command, "plugins", "start notes"}, {:open_picker, :plugins}]} =
             YachTui.Model.handle_key(off, %Key{code: " ", kind: "press"})

    changed = %Yach.Event{session_id: model.session_id, type: :plugins_changed, data: %{}}
    assert {_model, [{:open_picker, :plugins}]} = YachTui.Model.apply_event(model, changed)

    assert {:noreply, ^model, [{:open_picker, {:plugin, "notes"}}]} =
             YachTui.Model.handle_key(model, %Key{code: "enter", kind: "press"})

    setting = %{default: nil, doc: "d", modified?: false, value: nil}

    details =
      Map.merge(notes, %{
        skills: [%Yach.Skill{name: "note-taking", description: "How to take notes"}],
        agents: [],
        settings: [
          Map.merge(setting, %{key: "plugins.notes.verbose", type: :boolean, value: false}),
          Map.merge(setting, %{key: "plugins.notes.token", type: :secret, doc: "API token"})
        ]
      })

    {model, []} =
      YachTui.Model.effect_result(model, {:open_picker, {:plugin, "notes"}}, {:ok, details})

    screen = draw(model)
    assert screen =~ "notes  global  ready"
    assert screen =~ "note_add  Adds a note"
    assert screen =~ "/notes  Lists notes"
    assert screen =~ "guard  before_tool_call"
    assert screen =~ "slow  before_compact  off"
    assert screen =~ "log  turn_finished"
    assert screen =~ "note-taking  How to take notes"
    assert screen =~ "[enter] edit setting  [del] reset  [esc] back"

    assert {_model, [{:open_picker, {:plugin, "notes"}}]} =
             YachTui.Model.apply_event(model, changed)

    assert {:noreply, ^model, [{:open_picker, :plugins}]} =
             YachTui.Model.handle_key(model, %Key{code: "esc", kind: "press"})

    verbose = type(model, "verbose")

    assert {:noreply, ^verbose,
            [{:cycle_setting, "plugins.notes.verbose"}, {:open_picker, {:plugin, "notes"}}]} =
             YachTui.Model.handle_key(verbose, %Key{code: "enter", kind: "press"})

    assert {:noreply, ^verbose,
            [{:reset_setting, "plugins.notes.verbose"}, {:open_picker, {:plugin, "notes"}}]} =
             YachTui.Model.handle_key(verbose, %Key{code: "delete", kind: "press"})

    {:noreply, asking, []} =
      YachTui.Model.handle_key(type(model, "token"), %Key{code: "enter", kind: "press"})

    asking = type(asking, "s3cret")
    screen = draw(asking)
    assert screen =~ "plugins.notes.token"
    refute screen =~ "s3cret"

    assert {:noreply, saved, [{:set_secret, "plugins.notes.token", "s3cret"}]} =
             YachTui.Model.handle_key(asking, %Key{code: "enter", kind: "press"})

    assert saved.dialogs == []

    assert {gone, [{:open_picker, :plugins}]} =
             YachTui.Model.effect_result(
               model,
               {:open_picker, {:plugin, "notes"}},
               {:error, :unknown_plugin}
             )

    assert gone.notice =~ "notes"
  end

  defp type(model, text) do
    Enum.reduce(String.graphemes(text), model, fn char, model ->
      {:noreply, model, []} = YachTui.Model.handle_key(model, %Key{code: char, kind: "press"})
      model
    end)
  end

  @tag :tmp_dir
  test "/settings lists, toggles, resets, pre-fills edits and sets directly", %{tmp_dir: cwd} do
    Yach.SettingsHelper.put_settings([])
    {_id, pid} = start_app(cwd: cwd)

    submit(pid, "/settings")
    assert_screen(pid, "settings")
    for char <- String.graphemes("codemode"), do: press(pid, char)
    assert_screen(pid, "tools.codemode")

    press(pid, "enter")
    eventually(fn -> Yach.Settings.get("tools.codemode") == true end)
    assert state(pid).picker.kind == :settings

    press(pid, "delete")
    eventually(fn -> Yach.Settings.get("tools.codemode") == false end)

    for _ <- 1..8, do: press(pid, "backspace")
    for char <- String.graphemes("jobs.timeout"), do: press(pid, char)
    assert_screen(pid, "jobs.timeout")
    press(pid, "enter")
    eventually(fn -> state(pid).picker == nil end)
    assert ExRatatui.textarea_get_value(state(pid).textarea) == "/settings jobs.timeout 30m"

    for _ <- 1..3, do: press(pid, "backspace")
    submit(pid, "1h")
    eventually(fn -> Yach.Settings.get("jobs.timeout") == 3_600_000 end)
    assert_screen(pid, "jobs.timeout set to 1h")

    submit(pid, "/settings jobs.timeout soon")
    assert_screen(pid, "expected a duration")
  end

  @tag :tmp_dir
  test "/settings groups settings into tabs that arrows switch and a query searches across",
       %{tmp_dir: cwd} do
    Yach.SettingsHelper.put_settings([{"team.depth", "2"}])
    {_id, pid} = start_app(cwd: cwd)

    submit(pid, "/settings")
    assert_screen(pid, "Defaults")
    assert_screen(pid, "Team \u25cf1")
    assert state(pid).picker.tab == "defaults"
    assert Enum.all?(state(pid).picker.items, &String.starts_with?(elem(&1, 1).key, "defaults."))

    press(pid, "left")
    assert state(pid).picker.tab == "tui"
    assert_screen(pid, "show_thinking")

    press(pid, "right")
    press(pid, "right")
    assert state(pid).picker.tab == "tools"
    press(pid, "down")
    press(pid, "down")
    press(pid, "down")
    assert Picker.selected_value(state(pid).picker).key == "tools.codemode"
    press(pid, "enter")
    eventually(fn -> Yach.Settings.get("tools.codemode") == true end)

    eventually(fn ->
      Picker.setting_tabs(state(pid).picker) |> List.keyfind("tools", 0) == {"tools", 1}
    end)

    assert state(pid).picker.tab == "tools"
    assert Picker.selected_value(state(pid).picker).key == "tools.codemode"

    for char <- String.graphemes("idle_t"), do: press(pid, char)
    assert_screen(pid, "team.idle_timeout")
    assert [%{key: "team.idle_timeout"}] = Enum.map(state(pid).picker.items, &elem(&1, 1))
  end

  defp start_app(opts) do
    id = start_session(opts)
    :ok = Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)
    {:ok, pid} = YachTui.App.start_link(session_id: id, test_mode: {100, 30}, name: nil)
    {id, pid}
  end

  defp submit(pid, text) do
    for char <- String.graphemes(text), do: press(pid, char)
    press(pid, "enter")
  end

  defp press(pid, code, modifiers \\ []),
    do: :ok = Runtime.inject_event(pid, %Key{code: code, kind: "press", modifiers: modifiers})

  defp eventually(fun, attempts \\ 50) do
    cond do
      fun.() ->
        :ok

      attempts > 0 ->
        Process.sleep(20)
        eventually(fun, attempts - 1)

      true ->
        flunk("condition never held")
    end
  end

  defp state(pid), do: :sys.get_state(pid).user_state

  defp draw(model) do
    terminal = ExRatatui.init_test_terminal(100, 30)

    :ok =
      ExRatatui.draw(
        terminal,
        YachTui.View.render(model, %ExRatatui.Frame{width: 100, height: 30})
      )

    ExRatatui.get_buffer_content(terminal)
  end

  defp assert_screen(pid, expected, attempts \\ 50) do
    screen = :sys.get_state(pid).terminal_ref |> ExRatatui.get_buffer_content()

    if screen =~ expected do
      :ok
    else
      if attempts > 0 do
        Process.sleep(20)
        assert_screen(pid, expected, attempts - 1)
      else
        flunk("expected screen to contain #{inspect(expected)}:\n#{screen}")
      end
    end
  end
end
