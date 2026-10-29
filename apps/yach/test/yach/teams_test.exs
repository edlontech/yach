defmodule Yach.TeamsTest do
  use Yach.DataCase

  alias Yach.Session.Registry
  alias Yach.Teams

  test "a team crash-looping past its restart intensity stops only itself" do
    teams = Process.whereis(Teams)
    other = Teams.ensure(Ecto.UUID.generate())
    looping = Ecto.UUID.generate()
    assert Teams.ensure(looping) == Teams.ensure(looping)

    for _ <- 1..4 do
      pid = wait_for_team(looping)
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    end

    Process.sleep(50)
    assert Registry.whereis({:team, looping}) == nil
    assert Process.whereis(Teams) == teams
    assert Process.alive?(other)
    assert is_pid(Teams.ensure(looping))
  end

  test "a team that stops normally takes its supervisor with it" do
    before = DynamicSupervisor.count_children(Teams).active
    pid = Teams.ensure(Ecto.UUID.generate())
    assert DynamicSupervisor.count_children(Teams).active == before + 1
    :ok = GenServer.stop(pid, :normal)
    Process.sleep(50)
    assert DynamicSupervisor.count_children(Teams).active == before
  end

  defp wait_for_team(team_id, tries \\ 50) do
    case Registry.whereis({:team, team_id}) do
      nil when tries > 0 ->
        Process.sleep(10)
        wait_for_team(team_id, tries - 1)

      pid when is_pid(pid) ->
        pid
    end
  end
end
