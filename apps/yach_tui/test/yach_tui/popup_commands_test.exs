defmodule YachTui.PopupCommandsTest do
  use YachTui.SessionCase, async: false

  alias ExRatatui.Event.Key
  alias ExRatatui.Runtime
  alias Yach.Session

  @tag :tmp_dir
  test "/skills opens a filterable popup and Enter arms the selected skill", %{tmp_dir: cwd} do
    dir = Path.join(cwd, ".yach/skills/popup-test")
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "SKILL.md"),
      "---\nname: popup-test\ndescription: Popup test instructions\n---\nUse these instructions.\n"
    )

    :ok = Yach.ProjectTrust.grant(cwd)
    {id, pid} = start_app(cwd: cwd)
    before = state(pid).transcript.entries

    submit(pid, "/skills")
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
    assert screen =~ "[enter] tools  [space] on/off  [ctrl+r] reconnect"

    assert {:noreply, ^model, [{:mcp_server, "docs", false}, {:open_picker, :mcp}]} =
             YachTui.Model.handle_key(model, %Key{code: " ", kind: "press"})

    off = [%{hd(servers) | enabled: false, reason: nil, warnings: []}]
    {off_model, []} = YachTui.Model.effect_result(model, {:open_picker, :mcp}, off)
    assert draw(off_model) =~ "\u2298 docs  project  disabled  3 tools"

    assert {:noreply, _, [{:mcp_server, "docs", true}, {:open_picker, :mcp}]} =
             YachTui.Model.handle_key(off_model, %Key{code: " ", kind: "press"})

    assert {:noreply, ^model, [{:command, "mcp", "reconnect docs"}, {:open_picker, :mcp}]} =
             YachTui.Model.handle_key(model, %Key{code: "r", kind: "press", modifiers: ["ctrl"]})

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
    hint = "[enter] tools  [space] on/off  [ctrl+r] reconnect  [ctrl+l] auth"
    assert String.length(hint) <= 66
    assert draw(model) =~ hint <> "─"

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

  defp press(pid, code), do: :ok = Runtime.inject_event(pid, %Key{code: code, kind: "press"})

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
