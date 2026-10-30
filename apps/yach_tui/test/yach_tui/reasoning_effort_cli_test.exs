defmodule YachTui.ReasoningEffortCLITest do
  use ExUnit.Case, async: false
  alias Ecto.Adapters.SQL.Sandbox
  alias Mix.Tasks.Yach, as: YachTask

  setup do
    :ok = Sandbox.checkout(Yach.Repo)
    Sandbox.mode(Yach.Repo, {:shared, self()})
    :ok
  end

  test "new sessions inherit the effort of the most recently used session" do
    {:ok, id} = YachTask.open_session(model: "fake:m")
    on_exit(fn -> Yach.Sessions.stop(id) end)
    assert Yach.Session.info(id).reasoning_effort == nil

    :ok = Yach.Session.set_effort(id, :high)

    {:ok, next} = YachTask.open_session(model: "fake:m")
    on_exit(fn -> Yach.Sessions.stop(next) end)
    assert Yach.Session.info(next).reasoning_effort == :high

    :ok = Yach.Session.set_effort(next, nil)

    {:ok, cleared} = YachTask.open_session(model: "fake:m")
    on_exit(fn -> Yach.Sessions.stop(cleared) end)
    assert Yach.Session.info(cleared).reasoning_effort == nil
  end
end
