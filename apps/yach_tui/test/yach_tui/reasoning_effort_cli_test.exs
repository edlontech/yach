defmodule YachTui.ReasoningEffortCLITest do
  use ExUnit.Case, async: false
  alias Ecto.Adapters.SQL.Sandbox
  alias Mix.Tasks.Yach, as: YachTask

  setup do
    owner = Sandbox.start_owner!(Yach.Repo, shared: true)
    on_exit(fn -> Sandbox.stop_owner(owner) end)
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

  test "defaults settings win over the most recently used session" do
    {:ok, id} = YachTask.open_session(model: "fake:m")
    on_exit(fn -> Yach.Sessions.stop(id) end)
    :ok = Yach.Session.set_effort(id, :high)

    Yach.SettingsHelper.put_settings([
      {"defaults.model", "fake:other"},
      {"defaults.effort", "low"}
    ])

    {:ok, next} = YachTask.open_session([])
    on_exit(fn -> Yach.Sessions.stop(next) end)
    assert %{model: "fake:other", reasoning_effort: :low} = Yach.Session.info(next)
  end
end
