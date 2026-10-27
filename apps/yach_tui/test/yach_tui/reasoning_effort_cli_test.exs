defmodule YachTui.ReasoningEffortCLITest do
  use ExUnit.Case, async: false

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Yach.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Yach.Repo, {:shared, self()})
    :ok
  end

  test "new sessions inherit the effort of the most recently used session" do
    {:ok, id} = Mix.Tasks.Yach.open_session(model: "fake:m")
    on_exit(fn -> Yach.Sessions.stop(id) end)
    assert Yach.Session.info(id).reasoning_effort == nil

    :ok = Yach.Session.set_effort(id, :high)

    {:ok, next} = Mix.Tasks.Yach.open_session(model: "fake:m")
    on_exit(fn -> Yach.Sessions.stop(next) end)
    assert Yach.Session.info(next).reasoning_effort == :high

    :ok = Yach.Session.set_effort(next, nil)

    {:ok, cleared} = Mix.Tasks.Yach.open_session(model: "fake:m")
    on_exit(fn -> Yach.Sessions.stop(cleared) end)
    assert Yach.Session.info(cleared).reasoning_effort == nil
  end
end
