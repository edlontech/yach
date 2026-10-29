defmodule Yach.Commands.AgentTest do
  use ExUnit.Case, async: true
  use Mimic

  alias Yach.Commands.Agent

  test "spawns the named agent and notifies its handle" do
    expect(Yach.Team, :spawn, fn "root", "engineer", "fix the flaky test", [context: :fresh] ->
      {:ok, "engineer-1"}
    end)

    expect(Yach.UI, :notify, fn %{session_id: "root"}, "spawned engineer-1" -> :ok end)
    assert :ok = Agent.call(" engineer fix the flaky test ", %{session_id: "root"})
    assert Agent.name() == "agent"
    assert is_binary(Agent.description())
  end

  test "missing name or task returns usage" do
    for args <- ["", "  ", "engineer", "engineer   "] do
      assert {:error, "usage: /agent <name> <task>"} = Agent.call(args, %{session_id: "root"})
    end
  end

  test "returns readable spawn failures" do
    expect(Yach.Team, :spawn, fn "root", "missing", "work", _ ->
      {:error, %Yach.Error.Invalid.AgentNotFound{name: "missing"}}
    end)

    assert {:error, "Agent not found: missing"} =
             Agent.call("missing work", %{session_id: "root"})
  end
end
