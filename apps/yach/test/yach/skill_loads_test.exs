defmodule Yach.SkillLoadsTest do
  use Yach.DataCase

  alias Yach.Skills

  @attribution %{session_id: "s1", cwd: "/tmp/project"}

  test "record_load stores the source so load_stats counts it" do
    assert :ok = Skills.record_load("demo", :model, @attribution)
    assert :ok = Skills.record_load("demo", :user, @attribution)

    assert %{"demo" => %{model: 1, user: 1}} = Skills.load_stats()
  end

  test "record_load never raises when the store is unavailable" do
    Mimic.stub(Yach.Repo, :insert_all, fn _table, _rows -> exit(:noproc) end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = Skills.record_load("demo", :model, @attribution)
      end)

    assert log =~ "skill load not recorded"
  end
end
