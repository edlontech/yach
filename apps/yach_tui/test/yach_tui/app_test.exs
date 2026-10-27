defmodule YachTui.AppTest do
  @moduledoc """
  Drives `YachTui.App` headlessly against a real session and a scripted provider.

  The screen is read through `:sys.get_state(pid).terminal_ref`, a test-only
  dependency on ex_ratatui runtime internals; `YachTui.ViewTest` covers the
  same rendering through the public `View.render/2` if that field moves.
  """
  use YachTui.SessionCase, async: false

  alias ExRatatui.Event.Key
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

    submit(pid, "/tools")
    assert_screen(pid, "read:")
    assert_screen(pid, "bash:")

    submit(pid, "/nope")
    assert_screen(pid, "unknown command /nope")

    submit(pid, "/help")
    assert_screen(pid, "/tools  list the registered tools")
    assert_screen(pid, "/quit  exit")
  end

  test "the command menu lists runtime commands and Enter runs the selected one" do
    {_id, pid} = start_app()

    for char <- String.graphemes("/to"), do: press(pid, char)
    assert_screen(pid, "/tools  list the registered tools")

    press(pid, "enter")
    assert_screen(pid, "bash:")
  end

  test "streamed deltas are measured while runtime messages stay queued" do
    id = start_session()
    {:ok, model} = YachTui.App.mount(session_id: id, test_mode: {100, 30})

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
