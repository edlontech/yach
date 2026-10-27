defmodule YachTui.PermissionModeCLITest do
  use ExUnit.Case, async: false

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Yach.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Yach.Repo, {:shared, self()})
    :ok
  end

  test "CLI options reject unknown modes and set or restore session modes" do
    assert {:error, "unknown mode nope; use ask, auto or yolo"} =
             Mix.Tasks.Yach.open_session(mode: "nope")

    {:ok, id} = Mix.Tasks.Yach.open_session(model: "fake:m", mode: "yolo")
    on_exit(fn -> Yach.Sessions.stop(id) end)
    assert Yach.Session.info(id).permission_mode == :yolo
    assert {:ok, ^id} = Mix.Tasks.Yach.open_session(resume: id)
    assert Yach.Session.info(id).permission_mode == :yolo
    assert {:ok, ^id} = Mix.Tasks.Yach.open_session(resume: id, mode: "auto")
    assert Yach.Session.info(id).permission_mode == :auto
  end

  test "new sessions inherit the mode of the most recently used session" do
    {:ok, id} = Mix.Tasks.Yach.open_session(model: "fake:m", mode: "yolo")
    on_exit(fn -> Yach.Sessions.stop(id) end)

    {:ok, next} = Mix.Tasks.Yach.open_session(model: "fake:m")
    on_exit(fn -> Yach.Sessions.stop(next) end)
    assert Yach.Session.info(next).permission_mode == :yolo

    {:ok, overridden} = Mix.Tasks.Yach.open_session(model: "fake:m", mode: "auto")
    on_exit(fn -> Yach.Sessions.stop(overridden) end)
    assert Yach.Session.info(overridden).permission_mode == :auto

    previous = System.get_env("YACH_MODE")
    System.put_env("YACH_MODE", "ask")

    on_exit(fn ->
      if previous, do: System.put_env("YACH_MODE", previous), else: System.delete_env("YACH_MODE")
    end)

    {:ok, from_env} = Mix.Tasks.Yach.open_session(model: "fake:m")
    on_exit(fn -> Yach.Sessions.stop(from_env) end)
    assert Yach.Session.info(from_env).permission_mode == :ask
  end
end
