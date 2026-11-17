defmodule YachTui.DialogFlowTest do
  @moduledoc """
  Drives `YachTui.App` headlessly through confirm dialogs, widgets, effective
  tool arguments and the project trust prompt. Screen reads use the same
  runtime internals as `YachTui.AppTest`.
  """
  use YachTui.SessionCase, async: false

  alias ExRatatui.Event.Key
  alias ExRatatui.Runtime
  alias Yach.Session

  setup do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, opts ->
      opts[:stream].(%Sycophant.StreamChunk{type: :text_delta, data: "streamed behind"})
      send(owner, :streamed)
      response(model, messages, "streamed behind")
    end)

    :ok
  end

  test "y approves a confirm and the popup goes away" do
    {id, pid} = start_app()
    confirm(id, "Proceed with alpha?")
    assert_screen(pid, "Proceed with alpha?")
    assert_screen(pid, "[y] yes")
    press(pid, "y")

    assert_receive %Yach.Event{type: :command_finished, data: %{result: :ok}}, 2_000
    refute_screen(pid, "Proceed with alpha?")
  end

  test "esc cancels a confirm" do
    {id, pid} = start_app()
    confirm(id, "Cancel me?")
    assert_screen(pid, "Cancel me?")
    press(pid, "esc")

    assert_receive %Yach.Event{
                     type: :command_finished,
                     data: %{result: {:error, %Yach.Error.Command.Failed{} = error}}
                   },
                   2_000

    assert Exception.message(error) =~ "cancelled"
  end

  test "concurrent requests are shown one after the other" do
    {id, pid} = start_app()
    confirm(id, "First request?")
    assert_screen(pid, "First request?")
    confirm(id, "Second request?")
    assert_receive %Yach.Event{type: :ui_request, data: %{prompt: "Second request?"}}
    Process.sleep(50)
    refute screen(pid) =~ "Second request?"
    press(pid, "y")
    assert_screen(pid, "Second request?")
    press(pid, "y")
    assert_receive %Yach.Event{type: :command_finished, data: %{result: :ok}}, 2_000
    assert_receive %Yach.Event{type: :command_finished, data: %{result: :ok}}, 2_000
  end

  test "a request addressed to another client is not shown" do
    id = start_session()
    :ok = Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)
    {:ok, other} = Session.attach_client(id)
    {:ok, pid} = YachTui.App.start_link(session_id: id, test_mode: {100, 30}, name: nil)
    eventually(fn -> state(pid).client_id end)

    confirm(id, "Not for the TUI?")
    assert_receive %Yach.Event{type: :ui_request, data: %{client_id: ^other} = request}
    Process.sleep(50)
    refute_screen(pid, "Not for the TUI?")
    :ok = Session.ui_reply(id, request.request_id, {:ok, true})
    assert_receive %Yach.Event{type: :command_finished, data: %{result: :ok}}, 2_000
  end

  test "a repeated attach to the same server still receives confirms" do
    {id, pid} = start_app()
    first = eventually(fn -> state(pid).client_id end)
    send(pid, %Yach.Event{session_id: id, type: :session_started, data: %{}})
    eventually(fn -> state(pid).client_id != first end)

    confirm(id, "After re-attach?")
    assert_screen(pid, "After re-attach?")
    press(pid, "y")
    assert_receive %Yach.Event{type: :command_finished, data: %{result: :ok}}, 2_000
  end

  test "text streamed while the modal is open shows once it closes" do
    {id, pid} = start_app()
    confirm(id, "Hold on?")
    assert_screen(pid, "Hold on?")
    assert :ok = Session.prompt(id, "go")
    assert_receive :streamed, 2_000
    assert_receive %Yach.Event{type: :turn_finished}, 2_000
    press(pid, "y")
    refute_screen(pid, "Hold on?")
    assert_screen(pid, "streamed behind")
  end

  test "widgets render above the status line and nil removes them" do
    {id, pid} = start_app()
    widget = fn lines -> %{source: "core", key: "w", lines: lines} end
    send(pid, %Yach.Event{session_id: id, type: :ui_widget, data: widget.(["WIDGET LINE"])})
    assert_screen(pid, "WIDGET LINE")

    rows = String.split(screen(pid), "\n")
    widget_row = Enum.find_index(rows, &(&1 =~ "WIDGET LINE"))
    status_row = Enum.find_index(rows, &(&1 =~ "idle"))
    assert widget_row < status_row

    send(pid, %Yach.Event{session_id: id, type: :ui_widget, data: widget.(nil)})
    refute_screen(pid, "WIDGET LINE")
  end

  test "a segment shows on the bottom row and survives a re-attach" do
    {id, pid} = start_app()
    server = Yach.Session.Registry.whereis({:server, id})
    segment = %{text: "SEGMENT", color: :green, align: :right, priority: 0}
    :ok = GenServer.call(server, {:ui, :segment, "p", "k", segment})
    assert_screen(pid, "SEGMENT")
    assert pid |> screen() |> String.split("\n", trim: true) |> List.last() =~ "SEGMENT"

    send(pid, %Yach.Event{session_id: id, type: :session_started, data: %{}})
    assert_screen(pid, "session recovered")
    assert screen(pid) =~ "SEGMENT"
  end

  test "a prepared event shows the effective arguments in the tool header" do
    {id, pid} = start_app()
    call = %Sycophant.ToolCall{id: "c1", name: "read", arguments: %{"path" => "original.txt"}}
    send(pid, %Yach.Event{session_id: id, type: :tool_call_started, data: %{tool_call: call}})
    assert_screen(pid, "read original.txt")

    send(pid, %Yach.Event{
      session_id: id,
      type: :tool_call_prepared,
      data: %{tool_call_id: "c1", arguments: %{"path" => "effective.txt"}}
    })

    assert_screen(pid, "read effective.txt")
  end

  @tag :tmp_dir
  test "an untrusted project with skills asks for trust and y grants it", %{tmp_dir: cwd} do
    File.mkdir_p!(Path.join(cwd, ".yach/skills"))
    {_id, pid} = start_app(cwd: cwd)
    assert_screen(pid, "Trust project")
    press(pid, "y")
    refute_screen(pid, "Trust project")
    assert eventually(fn -> Yach.ProjectTrust.trusted?(cwd) end)
  end

  @tag :tmp_dir
  test "an untrusted project with only AGENTS.md asks for trust", %{tmp_dir: cwd} do
    File.write!(Path.join(cwd, "AGENTS.md"), "rules")
    {_id, pid} = start_app(cwd: cwd)
    assert_screen(pid, "Trust project")
  end

  @tag :tmp_dir
  test "n declines trust and closes the prompt", %{tmp_dir: cwd} do
    File.mkdir_p!(Path.join(cwd, ".agents/skills"))
    {id, pid} = start_app(cwd: cwd)
    assert_screen(pid, "Trust project")
    press(pid, "n")
    refute_screen(pid, "Trust project")
    refute Yach.ProjectTrust.trusted?(cwd)

    server = Yach.Session.Registry.whereis({:server, id})
    segment = %{text: "KEEP ME", color: nil, align: :left, priority: 0}
    :ok = GenServer.call(server, {:ui, :segment, "p", "w", segment})
    assert_screen(pid, "KEEP ME")

    submit(pid, "/plugins reload")
    assert_screen(pid, "Trust project")
    assert screen(pid) =~ "KEEP ME"
  end

  @tag :tmp_dir
  test "a trusted or plain project is not asked", %{tmp_dir: tmp} do
    trusted = Path.join(tmp, "trusted")
    plain = Path.join(tmp, "plain")
    File.mkdir_p!(Path.join(trusted, ".yach/skills"))
    File.mkdir_p!(plain)
    :ok = Yach.ProjectTrust.grant(trusted)

    for cwd <- [trusted, plain] do
      {_id, pid} = start_app(cwd: cwd)
      eventually(fn -> state(pid).client_id end)
      refute screen(pid) =~ "Trust project"
    end
  end

  test "an input dialog collects a line; enter submits and esc cancels" do
    {id, pid} = start_app()
    input(id, "Your name?")
    assert_screen(pid, "Your name?")
    assert_screen(pid, "[enter] submit")
    for code <- ["a", "b", "backspace", "c"], do: press(pid, code)
    assert_screen(pid, "> ac")
    press(pid, "enter")
    assert_receive {:input_result, {:ok, "ac"}}, 2_000
    refute_screen(pid, "Your name?")

    input(id, "Again?")
    assert_screen(pid, "Again?")
    press(pid, "esc")
    assert_receive {:input_result, {:error, :cancelled}}, 2_000

    input(id, "Token?")
    assert_screen(pid, "Token?")
    :ok = Runtime.inject_event(pid, %ExRatatui.Event.Paste{content: "sk-pasted"})
    press(pid, "enter")
    assert_receive {:input_result, {:ok, "sk-pasted"}}, 2_000
    refute ExRatatui.textarea_get_value(state(pid).textarea) =~ "sk-pasted"
  end

  @db_options [
    %{label: "Postgres", description: "Managed, already in the stack"},
    %{label: "SQLite", description: nil}
  ]
  @feature_options [
    %{label: "Caching", description: "HTTP cache"},
    %{label: "Metrics", description: nil}
  ]

  test "a select dialog picks one option with the arrows" do
    {id, pid} = start_app()
    select(id, "Which database?", @db_options, [])
    assert_screen(pid, "Which database?")
    assert_screen(pid, "> Postgres")
    assert_screen(pid, "Managed, already in the stack")
    assert_screen(pid, "Type your own answer")
    refute_screen(pid, "[space] toggle")
    press(pid, "down")
    assert_screen(pid, "> SQLite")
    press(pid, "enter")
    assert_receive {:select_result, {:ok, ["SQLite"]}}, 2_000
    refute_screen(pid, "Which database?")

    select(id, "Again?", @db_options, [])
    assert_screen(pid, "Again?")
    press(pid, "esc")
    assert_receive {:select_result, {:error, :cancelled}}, 2_000
  end

  test "a multi select toggles with space and falls back to the highlighted row" do
    {id, pid} = start_app()
    select(id, "Which features?", @feature_options, multi: true)
    assert_screen(pid, "> [ ] Caching")
    assert_screen(pid, "[space] toggle")
    press(pid, " ")
    press(pid, "down")
    press(pid, " ")
    assert_screen(pid, "[x] Caching")
    assert_screen(pid, "> [x] Metrics")
    press(pid, "enter")
    assert_receive {:select_result, {:ok, ["Caching", "Metrics"]}}, 2_000

    select(id, "Nothing toggled?", @feature_options, multi: true)
    assert_screen(pid, "Nothing toggled?")
    press(pid, "down")
    press(pid, "enter")
    assert_receive {:select_result, {:ok, ["Metrics"]}}, 2_000
  end

  test "the last row of a select turns into a text input" do
    {id, pid} = start_app()
    select(id, "Which language?", @db_options, [])
    assert_screen(pid, "Which language?")
    press(pid, "down")
    press(pid, "down")
    assert_screen(pid, "> Type your own answer")
    press(pid, "enter")
    assert_screen(pid, "[enter] submit")
    for code <- ["z", "i", "g"], do: press(pid, code)
    assert_screen(pid, "> zig")
    press(pid, "enter")
    assert_receive {:select_result, {:ok, ["zig"]}}, 2_000
  end

  defp select(id, prompt, options, opts) do
    name = "select_#{System.unique_integer([:positive])}"

    :ok =
      Yach.Command.Registry.register(%Yach.Command.Entry{
        name: name,
        description: "t",
        dispatch: {__MODULE__, :run_select, [prompt, options, opts, self()]}
      })

    :ok = Session.command(id, name, "")
  end

  @doc false
  def run_select(prompt, options, opts, owner, _args, ctx) do
    send(owner, {:select_result, Yach.UI.select(ctx, prompt, options, opts)})
    :ok
  end

  defp input(id, prompt) do
    name = "input_#{System.unique_integer([:positive])}"

    :ok =
      Yach.Command.Registry.register(%Yach.Command.Entry{
        name: name,
        description: "t",
        dispatch: {__MODULE__, :run_input, [prompt, self()]}
      })

    :ok = Session.command(id, name, "")
  end

  @doc false
  def run_input(prompt, owner, _args, ctx) do
    send(owner, {:input_result, Yach.UI.input(ctx, prompt, [])})
    :ok
  end

  defp confirm(id, prompt) do
    name = "confirm_#{System.unique_integer([:positive])}"

    :ok =
      Yach.Command.Registry.register(%Yach.Command.Entry{
        name: name,
        description: "t",
        dispatch: {__MODULE__, :run_confirm, [prompt]}
      })

    :ok = Session.command(id, name, "")
  end

  @doc false
  def run_confirm(prompt, _args, ctx) do
    case Yach.UI.confirm(ctx, prompt, []) do
      {:ok, true} -> :ok
      {:ok, false} -> {:error, :declined}
      {:error, reason} -> {:error, reason}
    end
  end

  defp start_app(opts \\ []) do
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

  defp screen(pid), do: :sys.get_state(pid).terminal_ref |> ExRatatui.get_buffer_content()

  defp assert_screen(pid, expected) do
    eventually(fn -> screen(pid) =~ expected end) ||
      flunk("expected screen to match #{inspect(expected)}:\n#{screen(pid)}")
  end

  defp refute_screen(pid, unexpected) do
    eventually(fn -> not (screen(pid) =~ unexpected) end) ||
      flunk("expected screen not to match #{inspect(unexpected)}:\n#{screen(pid)}")
  end

  defp eventually(fun, attempts \\ 50) do
    case fun.() do
      result when result in [nil, false] and attempts > 0 ->
        Process.sleep(20)
        eventually(fun, attempts - 1)

      result ->
        result
    end
  end
end
