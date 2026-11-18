defmodule YachTui.ContinueCLITest do
  use ExUnit.Case, async: false
  alias Ecto.Adapters.SQL.Sandbox
  alias Mix.Tasks.Yach, as: YachTask

  setup do
    owner = Sandbox.start_owner!(Yach.Repo, shared: true)
    on_exit(fn -> Sandbox.stop_owner(owner) end)
    :ok
  end

  test "--continue resumes the latest session of the directory" do
    assert {:error, "no saved session in /tmp/continue-a"} =
             YachTask.open_session(continue: true, cwd: "/tmp/continue-a")

    {:ok, older} = YachTask.open_session(model: "fake:m", cwd: "/tmp/continue-a")
    on_exit(fn -> Yach.Sessions.stop(older) end)
    {:ok, latest} = YachTask.open_session(model: "fake:m", cwd: "/tmp/continue-a")
    on_exit(fn -> Yach.Sessions.stop(latest) end)
    {:ok, other} = YachTask.open_session(model: "fake:m", cwd: "/tmp/continue-b")
    on_exit(fn -> Yach.Sessions.stop(other) end)

    :ok = Yach.Sessions.stop(latest)
    assert {:ok, ^latest} = YachTask.open_session(continue: true, cwd: "/tmp/continue-a")
    assert Yach.Session.info(latest).cwd == "/tmp/continue-a"

    assert {:ok, ^latest} =
             YachTask.open_session(continue: true, cwd: "/tmp/continue-a", mode: "auto")

    assert Yach.Session.info(latest).permission_mode == :auto
  end

  test "--continue and --resume together are rejected" do
    assert {:error, "use either --resume or --continue"} =
             YachTask.open_session(continue: true, resume: "some-id")
  end
end
