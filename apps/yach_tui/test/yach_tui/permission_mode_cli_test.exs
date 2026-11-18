defmodule YachTui.PermissionModeCLITest do
  use ExUnit.Case, async: false
  alias Ecto.Adapters.SQL.Sandbox
  alias Mix.Tasks.Yach, as: YachTask

  setup do
    owner = Sandbox.start_owner!(Yach.Repo, shared: true)
    on_exit(fn -> Sandbox.stop_owner(owner) end)
    :ok
  end

  test "CLI options reject unknown modes and set or restore session modes" do
    assert {:error, "unknown mode nope; use ask, auto or yolo"} =
             YachTask.open_session(mode: "nope")

    {:ok, id} = YachTask.open_session(model: "fake:m", mode: "yolo")
    on_exit(fn -> Yach.Sessions.stop(id) end)
    assert Yach.Session.info(id).permission_mode == :yolo
    assert {:ok, ^id} = YachTask.open_session(resume: id)
    assert Yach.Session.info(id).permission_mode == :yolo
    assert {:ok, ^id} = YachTask.open_session(resume: id, mode: "auto")
    assert Yach.Session.info(id).permission_mode == :auto
  end

  test "new sessions inherit the mode of the most recently used session" do
    {:ok, id} = YachTask.open_session(model: "fake:m", mode: "yolo")
    on_exit(fn -> Yach.Sessions.stop(id) end)

    {:ok, next} = YachTask.open_session(model: "fake:m")
    on_exit(fn -> Yach.Sessions.stop(next) end)
    assert Yach.Session.info(next).permission_mode == :yolo

    {:ok, overridden} = YachTask.open_session(model: "fake:m", mode: "auto")
    on_exit(fn -> Yach.Sessions.stop(overridden) end)
    assert Yach.Session.info(overridden).permission_mode == :auto

    Yach.SettingsHelper.put_settings([{"defaults.mode", "ask"}])

    {:ok, from_setting} = YachTask.open_session(model: "fake:m")
    on_exit(fn -> Yach.Sessions.stop(from_setting) end)
    assert Yach.Session.info(from_setting).permission_mode == :ask
  end
end
