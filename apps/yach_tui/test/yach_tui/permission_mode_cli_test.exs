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
end
