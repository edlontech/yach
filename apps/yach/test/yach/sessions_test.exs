defmodule Yach.SessionsTest do
  use Yach.DataCase

  alias Yach.Error.Invalid.MessageNotFound
  alias Yach.Error.Invalid.SessionNotFound
  alias Yach.Session
  alias Yach.Sessions
  alias Yach.Store

  setup do
    {:ok, ids} = Agent.start(fn -> [] end)

    on_exit(fn ->
      for id <- Agent.get(ids, & &1), do: Sessions.stop(id)
      Agent.stop(ids)
    end)

    {:ok,
     track: fn id ->
       Agent.update(ids, &[id | &1])
       id
     end}
  end

  test "unset model, mode and effort come from settings, then the last root session", %{
    track: track
  } do
    {:ok, first} = Sessions.start(model: "fake:m", mode: :yolo, effort: :high)
    track.(first)

    {:ok, inherited} = Sessions.start([])
    track.(inherited)
    assert %{model: "fake:m", permission_mode: :yolo} = Session.info(inherited)
    assert Session.info(inherited).reasoning_effort == :high

    {:ok, explicit} = Sessions.start(model: "fake:x", mode: :auto, effort: nil)
    track.(explicit)

    assert %{model: "fake:x", permission_mode: :auto, reasoning_effort: nil} =
             Session.info(explicit)

    Yach.SettingsHelper.put_settings([
      {"defaults.model", "fake:other"},
      {"defaults.mode", "ask"},
      {"defaults.effort", "low"}
    ])

    {:ok, configured} = Sessions.start([])
    track.(configured)

    assert %{model: "fake:other", permission_mode: :ask, reasoning_effort: :low} =
             Session.info(configured)
  end

  test "starts and forks independent teams while preserving the root", %{track: track} do
    {:ok, id} = Sessions.start(model: "fake:m")
    track.(id)
    assert {:ok, session} = Store.fetch_session(id)
    assert session.team_id == id

    {:ok, message} =
      Store.insert_message(%{session_id: id, message: Sycophant.Message.user("hi")})

    assert {:ok, fork_id} = Sessions.fork(id, message.id)
    track.(fork_id)
    assert {:ok, fork} = Store.fetch_session(fork_id)
    assert fork.team_id == fork_id
    assert fork.root_session_id == id
  end

  test "hides agent sessions from list", %{track: track} do
    {:ok, id} = Sessions.start(model: "fake:m")
    track.(id)

    assert {:ok, child} =
             Store.insert_session(%{
               id: Ecto.UUID.generate(),
               root_session_id: id,
               team_id: id,
               parent_session_id: id,
               agent: "researcher",
               handle: "researcher-1",
               agent_config: %{"model" => "fake:m"},
               model: "fake:m",
               cwd: File.cwd!()
             })

    assert {:ok, stored} = Store.fetch_session(child.id)
    assert stored.agent == "researcher"
    assert stored.handle == "researcher-1"
    assert stored.agent_config == %{"model" => "fake:m"}
    assert [%{id: ^id, team_id: ^id}] = Sessions.list()
  end

  test "start, stop, resume and list independent sessions", %{track: track} do
    {:ok, id} = Sessions.start(model: "fake:m")
    track.(id)
    {:ok, other} = Sessions.start(model: "fake:m")
    track.(other)
    assert id != other
    assert Session.status(id) == :idle
    assert Session.history(id) == []
    assert Session.history(other) == []
    assert Enum.any?(Sessions.list(), &(&1.id == id))

    assert :ok = Sessions.stop(id)
    assert {:error, %SessionNotFound{}} = Session.status(id)
    assert {:ok, ^id} = Sessions.resume(id)
    assert Session.status(id) == :idle
    assert {:error, %SessionNotFound{}} = Sessions.resume("missing")
  end

  test "repairs orphan tool calls when resuming", %{track: track} do
    id = Ecto.UUID.generate()

    {:ok, _} =
      Store.insert_session(%{id: id, root_session_id: id, model: "fake:m", cwd: File.cwd!()})

    c1 = %Sycophant.ToolCall{id: "c1", name: "read", arguments: %{}}
    c2 = %Sycophant.ToolCall{id: "c2", name: "bash", arguments: %{}}
    {:ok, user} = Store.insert_message(%{session_id: id, message: Sycophant.Message.user("hi")})
    assistant = %{Sycophant.Message.assistant("working") | tool_calls: [c1, c2]}
    {:ok, step} = Store.insert_message(%{session_id: id, parent_id: user.id, message: assistant})

    {:ok, _} =
      Store.insert_message(%{
        session_id: id,
        parent_id: step.id,
        message: Sycophant.Message.tool_result(c1, "ok")
      })

    handler_id = "session-test-#{id}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:yach, :session, :start],
        &__MODULE__.telemetry_message/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    assert {:ok, ^id} = Sessions.resume(id)
    track.(id)
    assert [_user, _assistant, _result, repaired] = Session.history(id)
    assert repaired.message.role == :tool_result
    assert repaired.message.tool_call_id == "c2"
    assert repaired.message.content == "interrupted"
    assert repaired.message.metadata["status"] == "interrupted"
    assert_receive {:started, %{session_id: ^id, recovered: true, repaired_orphans: 1}}
  end

  test "list keeps only the sessions of one directory when given cwd", %{track: track} do
    {:ok, here} = Sessions.start(model: "fake:m", cwd: "/tmp/project-a")
    track.(here)
    {:ok, there} = Sessions.start(model: "fake:m", cwd: "/tmp/project-b")
    track.(there)

    assert [%{id: ^here, cwd: "/tmp/project-a"}] = Sessions.list(cwd: "/tmp/project-a")
    assert Sessions.list(cwd: "/tmp/elsewhere") == []
    assert Enum.map(Sessions.list(), & &1.id) == [there, here]
  end

  test "list gives each session the first prompt the user typed", %{track: track} do
    {:ok, id} = Sessions.start(model: "fake:m")
    track.(id)
    assert [%{id: ^id, first_prompt: nil}] = Sessions.list()

    notice = %{Sycophant.Message.user("job finished") | metadata: %{"job" => %{"id" => "j1"}}}
    {:ok, row} = Store.insert_message(%{session_id: id, message: notice})
    user = Sycophant.Message.user("fix the flaky test")
    {:ok, row} = Store.insert_message(%{session_id: id, parent_id: row.id, message: user})
    assistant = Sycophant.Message.assistant("done")
    {:ok, row} = Store.insert_message(%{session_id: id, parent_id: row.id, message: assistant})
    later = Sycophant.Message.user("now the docs")
    {:ok, _} = Store.insert_message(%{session_id: id, parent_id: row.id, message: later})

    assert [%{id: ^id, first_prompt: "fix the flaky test"}] = Sessions.list()
  end

  test "set_model persists, broadcasts and survives a resume", %{track: track} do
    {:ok, id} = Sessions.start(model: "fake:m")
    track.(id)
    {:ok, other} = Sessions.start(model: "fake:other")
    track.(other)
    :ok = Session.subscribe(id)

    assert :ok = Session.set_model(id, "fake:next")
    assert_receive %Yach.Event{session_id: ^id, type: :model_changed, data: %{model: "fake:next"}}
    assert Session.info(id).model == "fake:next"
    assert hd(Sessions.list()).id == id

    assert :ok = Sessions.stop(id)
    assert {:ok, ^id} = Sessions.resume(id)
    assert Session.info(id).model == "fake:next"
    assert {:error, %SessionNotFound{}} = Session.set_model("missing", "fake:x")
  end

  test "forks from an ancestor and rejects another root", %{track: track} do
    {:ok, id} = Sessions.start(model: "fake:m")
    track.(id)
    {:ok, user} = Store.insert_message(%{session_id: id, message: Sycophant.Message.user("u1")})

    {:ok, assistant} =
      Store.insert_message(%{
        session_id: id,
        parent_id: user.id,
        message: Sycophant.Message.assistant("a1")
      })

    {:ok, _} =
      Store.insert_message(%{
        session_id: id,
        parent_id: assistant.id,
        message: Sycophant.Message.user("u2")
      })

    assert {:ok, fork} = Sessions.fork(id, assistant.id)
    track.(fork)
    assert Enum.map(Session.history(fork), & &1.id) == [user.id, assistant.id]
    assert {:error, %MessageNotFound{}} = Sessions.fork(id, "missing")
    assert {:error, %SessionNotFound{}} = Sessions.fork("missing", assistant.id)

    {:ok, other} = Sessions.start(model: "fake:m")
    track.(other)

    {:ok, alien} =
      Store.insert_message(%{session_id: other, message: Sycophant.Message.user("alien")})

    assert {:error, %MessageNotFound{}} = Sessions.fork(id, alien.id)
  end

  test "stopping a session emits session stop telemetry", %{track: track} do
    {:ok, id} = Sessions.start(model: "fake:m")
    track.(id)
    handler_id = "session-stop-#{id}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:yach, :session, :stop],
        &__MODULE__.telemetry_message/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    assert :ok = Sessions.stop(id)
    assert_receive {[:yach, :session, :stop], %{session_id: ^id}}
  end

  test "restarts the server while preserving subscriptions", %{track: track} do
    {:ok, id} = Sessions.start(model: "fake:m")
    track.(id)
    :ok = Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)
    assert :ok = Sessions.stop(id)

    {:ok, _} =
      Store.insert_message(%{session_id: id, message: Sycophant.Message.user("before crash")})

    assert {:ok, ^id} = Sessions.resume(id)
    before_crash = Session.history(id)
    old = Yach.Session.Registry.whereis({:server, id})
    Process.exit(old, :kill)

    assert_eventually(fn ->
      case Yach.Session.Registry.whereis({:server, id}) do
        pid when is_pid(pid) and pid != old -> Process.alive?(pid)
        _ -> false
      end
    end)

    assert Session.status(id) == :idle
    assert Session.history(id) == before_crash

    assert Enum.any?(Registry.lookup(Yach.PubSub, "session:" <> id), fn {pid, _} ->
             pid == self()
           end)
  end

  def telemetry_message(event, _measurements, metadata, owner) do
    if event == [:yach, :session, :start], do: send(owner, {:started, metadata})
    if event == [:yach, :session, :stop], do: send(owner, {event, metadata})
  end

  defp assert_eventually(fun, left \\ 20)
  defp assert_eventually(fun, 0), do: assert(fun.())

  defp assert_eventually(fun, left) do
    if fun.(),
      do: :ok,
      else:
        (
          Process.sleep(50)
          assert_eventually(fun, left - 1)
        )
  end
end
