defmodule YachTui.AppTest do
  @moduledoc """
  Drives `YachTui.App` headlessly against a real session and a scripted provider.

  The screen is read through `:sys.get_state(pid).terminal_ref`, a test-only
  dependency on ex_ratatui runtime internals; `YachTui.ViewTest` covers the
  same rendering through the public `View.render/2` if that field moves.
  """
  use YachTui.SessionCase, async: false

  alias ExRatatui.Event.Key
  alias ExRatatui.Event.Mouse
  alias ExRatatui.Runtime
  alias Yach.Session

  setup do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, opts ->
      last = List.last(messages)

      case {last.role, last.content} do
        {:user, "wait" <> _} ->
          send(owner, {:blocked, self()})
          receive do: (:go -> :ok)
          response(model, messages, "waited")

        {:user, "read " <> path} ->
          for part <- ["Let me ", "look."], do: opts[:stream].(text_delta(part))
          call = %Sycophant.ToolCall{id: "c1", name: "read", arguments: %{"path" => path}}
          response(model, messages, "Let me look.", [call])

        {:tool_result, _} ->
          opts[:stream].(text_delta("All done"))
          response(model, messages, "All done")

        {:user, text} ->
          response(model, messages, "echo " <> text)
      end
    end)

    :ok
  end

  @tag :tmp_dir
  test "a prompt streams, runs a tool and renders the result", %{tmp_dir: cwd} do
    File.write!(Path.join(cwd, "a.txt"), "hello\n")
    {id, pid} = start_app(cwd: cwd)

    submit(pid, "read a.txt")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 2_000

    assert_screen(pid, "> read a.txt")
    assert_screen(pid, "All done")
    assert_screen(pid, ~r/read a\.txt  ✓/)
    assert Session.status(id) == :idle
  end

  test "a prompt typed during a turn is queued and runs next" do
    {id, pid} = start_app()

    submit(pid, "wait")
    assert_receive {:blocked, worker}, 1_000
    submit(pid, "second")
    assert_screen(pid, "queued: second")

    send(worker, :go)
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 2_000
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 2_000

    assert_screen(pid, "echo second")
    refute screen(pid) =~ "queued:"

    assert for(%{message: %{role: :user, content: c}} <- Session.history(id), do: c) == [
             "wait",
             "second"
           ]
  end

  test "dragging over a reply copies its text and reports it" do
    owner = self()

    Mimic.stub(YachTui.Clipboard, :copy, fn text ->
      send(owner, {:copied, text})
      :ok
    end)

    {_id, pid} = start_app()

    submit(pid, "hello")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 2_000
    assert_screen(pid, "echo hello")

    rows = pid |> screen() |> String.split("\n")
    y = Enum.find_index(rows, &(&1 =~ "echo hello"))
    x = rows |> Enum.at(y) |> :binary.match("echo") |> elem(0)

    for {kind, col} <- [{"down", x}, {"drag", x + 9}, {"up", x + 9}],
        do: :ok = Runtime.inject_event(pid, %Mouse{kind: kind, button: "left", x: col, y: y})

    assert_receive {:copied, "echo hello"}
    assert_screen(pid, "copied 10 characters")
  end

  test "Esc cancels the running turn and the next prompt works" do
    {_id, pid} = start_app()

    submit(pid, "wait")
    assert_receive {:blocked, _worker}, 1_000
    press(pid, "esc")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :cancelled}}, 1_000
    assert_screen(pid, "cancelled")

    submit(pid, "again")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
    assert_screen(pid, "echo again")
  end

  test "a restarted server is announced and keeps working" do
    {id, pid} = start_app()
    submit(pid, "first")
    assert_receive %Yach.Event{type: :turn_finished}, 1_000

    Process.exit(Yach.Session.Registry.whereis({:server, id}), :kill)
    assert_screen(pid, "session recovered")

    submit(pid, "after crash")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 2_000
    assert_screen(pid, "echo after crash")
  end

  test "/fork switches the TUI to a new branch of the same root" do
    {id, pid} = start_app()
    submit(pid, "first")
    assert_receive %Yach.Event{type: :turn_finished}, 1_000

    submit(pid, "/fork")
    assert_screen(pid, "fork from message")
    press(pid, "enter")

    fork = eventually(fn -> (state(pid).session_id != id and state(pid).session_id) || nil end)
    on_exit(fn -> Yach.Sessions.stop(fork) end)
    assert Session.info(fork).root_session_id == id
    assert_screen(pid, "switched to " <> String.slice(fork, 0, 8))
    assert_screen(pid, "echo first")
  end

  test "runtime commands run through the session and render their output" do
    {_id, pid} = start_app()

    submit(pid, "/plugins")
    assert_screen(pid, "no plugins declared")
    press(pid, "esc")

    submit(pid, "/nope")
    assert_screen(pid, "unknown command /nope")

    submit(pid, "/help")
    assert_screen(pid, "/tools  list the registered tools")
    assert_screen(pid, "/quit  exit")
  end

  test "the command menu lists runtime commands and Enter runs the selected one" do
    {_id, pid} = start_app()

    for char <- String.graphemes("/plu"), do: press(pid, char)
    assert_screen(pid, "/plugins  list plugins, stop, start or restart one, or reload")

    press(pid, "enter")
    assert_screen(pid, "no plugins declared")
  end

  test "streamed deltas are measured while runtime messages stay queued" do
    id = start_session()
    {:ok, model, _opts} = YachTui.App.mount(session_id: id, test_mode: {100, 30})

    # The local runtime always keeps its next :poll queued behind the message it handles.
    send(self(), :poll)

    model =
      [status_changed: %{status: :generating}, reasoning_delta: %{text: "one\ntwo\nthree"}]
      |> Enum.reduce(model, fn {type, data}, model ->
        event = %Yach.Event{session_id: id, type: type, data: data}
        {:noreply, model} = YachTui.App.handle_info(event, model)
        model
      end)

    refute List.last(model.transcript.entries).dirty?
  end

  test "answers root asks while viewing a teammate" do
    {root, pid} = start_app()
    mate = start_mate(root)
    view(pid, mate)
    assert state(pid).root_id == root

    server = Yach.Session.Registry.whereis({:server, root})

    ask =
      Task.async(fn -> Yach.UI.confirm(%{server: server, handle: "engineer-1"}, "Ship?", []) end)

    assert_screen(pid, "[engineer-1] Ship?")
    press(pid, "y")
    assert Task.await(ask) == {:ok, true}

    :ok = Session.prompt(root, "from root")
    assert_receive %Yach.Event{session_id: ^root, type: :turn_finished}, 2_000

    submit(pid, "hello mate")
    assert_receive %Yach.Event{session_id: ^mate, type: :turn_finished}, 2_000
    assert_screen(pid, "> hello mate")
    assert Enum.any?(Session.history(mate), &(&1.message.content == "hello mate"))
    refute screen(pid) =~ "echo from root"

    press(pid, "b", ["ctrl"])
    assert_screen(pid, "echo from root")
    refute screen(pid) =~ "root › engineer-1"
    refute screen(pid) =~ "hello mate"
    assert state(pid).session_id == root
  end

  test "a stopped teammate is resumed and kept in view" do
    {root, pid} = start_app()
    mate = start_mate(root)
    view(pid, mate)
    client = state(pid).client_id

    :ok = Yach.Sessions.stop(mate)
    submit(pid, "hello")
    assert_screen(pid, "teammate stopped, resuming")
    assert eventually(fn -> Yach.Session.Registry.whereis({:server, mate}) end)
    assert_screen(pid, "root › engineer-1")

    assert {state(pid).root_id, state(pid).session_id, state(pid).client_id} ==
             {root, mate, client}
  end

  test "an attach falls back to the root when the viewed teammate is gone" do
    {root, pid} = start_app()
    mate = start_mate(root)
    view(pid, mate)
    client = state(pid).client_id

    :ok = Yach.Sessions.stop(mate)
    send(pid, %Yach.Event{session_id: root, type: :session_started, data: %{}})
    assert_screen(pid, "teammate unavailable, viewing the root")
    assert state(pid).session_id == root
    assert state(pid).client_id != client
    refute ("session:" <> mate) in Registry.keys(Yach.PubSub, pid)

    server = Yach.Session.Registry.whereis({:server, root})
    ask = Task.async(fn -> Yach.UI.confirm(%{server: server}, "Still there?", []) end)
    assert_screen(pid, "Still there?")
    press(pid, "y")
    assert Task.await(ask) == {:ok, true}
  end

  test "switching away while viewing a teammate leaves the whole team" do
    {root, pid} = start_app()
    mate = start_mate(root)
    view(pid, mate)

    submit(pid, "/new")
    new = eventually(fn -> (state(pid).root_id != root and state(pid).root_id) || nil end)
    on_exit(fn -> Yach.Sessions.stop(new) end)
    assert state(pid).session_id == new

    topics = Registry.keys(Yach.PubSub, pid)
    assert ("session:" <> new) in topics
    refute ("session:" <> root) in topics
    refute ("session:" <> mate) in topics

    server = Yach.Session.Registry.whereis({:server, root})
    assert Yach.UI.confirm(%{server: server}, "Anyone?", timeout: 100) == {:error, :no_client}
  end

  test "/agents-view prompts a teammate in its tile and Esc keeps the root subscribed" do
    {root, pid} = start_app()
    mate = start_mate(root)

    Mimic.stub(Yach.Team, :roster, fn ^root ->
      [%{handle: "engineer-1", session_id: mate, color: nil, status: :idle}]
    end)

    submit(pid, "/agents-view")
    assert_screen(pid, "engineer-1  idle")
    assert ("session:" <> mate) in Registry.keys(Yach.PubSub, pid)

    submit(pid, "hello mate")
    assert_receive %Yach.Event{session_id: ^mate, type: :turn_finished}, 2_000
    assert_screen(pid, "> hello mate")
    assert_screen(pid, "echo step 1")

    press(pid, "esc")
    eventually(fn -> state(pid).agents_view == nil end)
    topics = Registry.keys(Yach.PubSub, pid)
    refute ("session:" <> mate) in topics
    assert ("session:" <> root) in topics
  end

  defp start_app(opts \\ []) do
    id = start_session(opts)
    :ok = Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)
    {:ok, pid} = YachTui.App.start_link(session_id: id, test_mode: {100, 30}, name: nil)
    {id, pid}
  end

  defp start_mate(root) do
    {:ok, parent} = Yach.Store.fetch_session(root)

    agent = %Yach.Agent{
      name: "engineer",
      description: "Builds things",
      body: "You are an engineer.",
      max_turns: 5,
      idle_timeout: 60_000,
      budget_warning: 0.5,
      tools: ["read"],
      allowed_subagents: []
    }

    {:ok, mate} =
      Yach.Sessions.start_agent(%{
        parent: parent,
        agent: agent,
        handle: "engineer-1",
        context: :fresh
      })

    on_exit(fn -> Yach.Sessions.stop(mate) end)
    :ok = Session.subscribe(mate)
    on_exit(fn -> Session.unsubscribe(mate) end)
    mate
  end

  # No key opens a teammate yet, so this points the model at one and lets the
  # teammate's own :session_started run the real {:view, id} effect.
  defp view(pid, mate) do
    eventually(fn -> state(pid).client_id end)
    :sys.replace_state(pid, &put_in(&1.user_state.session_id, mate))
    send(pid, %Yach.Event{session_id: mate, type: :session_started, data: %{}})
    assert_screen(pid, "root › engineer-1")
  end

  defp submit(pid, text) do
    for char <- String.graphemes(text), do: press(pid, char)
    press(pid, "enter")
  end

  defp press(pid, code), do: :ok = Runtime.inject_event(pid, %Key{code: code, kind: "press"})

  defp press(pid, code, modifiers),
    do: :ok = Runtime.inject_event(pid, %Key{code: code, kind: "press", modifiers: modifiers})

  defp state(pid), do: :sys.get_state(pid).user_state

  defp screen(pid), do: :sys.get_state(pid).terminal_ref |> ExRatatui.get_buffer_content()

  defp assert_screen(pid, expected) do
    eventually(fn -> screen(pid) =~ expected end) ||
      flunk("expected screen to match #{inspect(expected)}:\n#{screen(pid)}")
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

  defp text_delta(text), do: %Sycophant.StreamChunk{type: :text_delta, data: text}
end
