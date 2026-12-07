defmodule Yach.A2A.DirectoryTest do
  use Yach.DataCase, async: false

  @moduletag :tmp_dir
  @moduletag :capture_log

  alias Yach.A2A.Directory
  alias Yach.ProjectTrust
  alias Yach.Test.A2AAgent

  setup %{tmp_dir: tmp} do
    home = Path.join(tmp, "home")
    cwd = Path.join(tmp, "project")
    File.mkdir_p!(home)
    File.mkdir_p!(cwd)
    start_directory!(home)
    %{home: home, cwd: cwd}
  end

  defp start_directory!(home) do
    Supervisor.terminate_child(Yach.Supervisor, Directory)
    {:ok, pid} = GenServer.start(Directory, [home: home], name: Directory)

    on_exit(fn ->
      if Process.alive?(pid), do: GenServer.stop(pid)
      Supervisor.restart_child(Yach.Supervisor, Directory)
    end)
  end

  defp write_a2a(dir, agents) do
    File.mkdir_p!(Path.join(dir, ".yach"))
    File.write!(Path.join(dir, ".yach/a2a.exs"), "%{agents: [#{agents}]}")
  end

  defp ids(cwd),
    do: cwd |> ProjectTrust.scope_keys() |> Directory.agents() |> Enum.map(&{&1.id, &1.scope})

  test "project agents load only once trusted and shadow global ones", %{home: home, cwd: cwd} do
    write_a2a(home, ~s|shared: [url: "https://global"], only_global: [url: "https://g"]|)
    write_a2a(cwd, ~s|shared: [url: "https://project"], only_project: [url: "https://p"]|)

    :ok = Directory.reload(cwd)
    assert ids(cwd) == [{"shared", :global}, {"only_global", :global}]

    assert {:error, "unknown agent only_project"} =
             Directory.fetch(ProjectTrust.scope_keys(cwd), "only_project", [])

    :ok = ProjectTrust.grant(cwd)
    :ok = Directory.reload(cwd)

    assert ids(cwd) == [
             {"shared", :project},
             {"only_project", :project},
             {"only_global", :global}
           ]
  end

  test "fetch caches cards and records failures", %{home: home, cwd: cwd} do
    fetches = :counters.new(1, [])

    agent =
      A2AAgent.start!(fn _ -> :hang end,
        card: fn base ->
          :counters.add(fetches, 1, 1)
          A2AAgent.card(base)
        end
      )

    broken = A2AAgent.start!(fn _ -> :hang end, card_status: 500)
    write_a2a(home, ~s|ok: [url: "#{agent.url}"], broken: [url: "#{broken.url}"]|)
    :ok = Directory.reload(cwd)
    keys = ProjectTrust.scope_keys(cwd)

    assert {:ok, %{id: "ok"}, %{"name" => "Test Agent"}} = Directory.fetch(keys, "ok", [])
    assert {:ok, _decl, _card} = Directory.fetch(keys, "ok", [])
    assert :counters.get(fetches, 1) == 1

    assert %{card: %{"name" => "Test Agent"}, error: nil} =
             Enum.find(Directory.agents(keys), &(&1.id == "ok"))

    assert {:error, message} = Directory.fetch(keys, "broken", [])
    assert message =~ "500"
    assert %{card: nil, error: ^message} = Enum.find(Directory.agents(keys), &(&1.id == "broken"))
  end

  test "a slow card never blocks the directory", %{home: home, cwd: cwd} do
    slow = A2AAgent.start!(fn _ -> :hang end, card_delay: 1_000)
    write_a2a(home, ~s|slow: [url: "#{slow.url}"]|)
    :ok = Directory.reload(cwd)
    keys = ProjectTrust.scope_keys(cwd)

    fetch = Task.async(fn -> Directory.fetch(keys, "slow", []) end)
    Process.sleep(100)

    {elapsed, [%{id: "slow", card: nil}]} =
      :timer.tc(fn -> Directory.agents(keys) end, :millisecond)

    assert elapsed < 100
    assert {:ok, _decl, _card} = Task.await(fetch)
  end

  test "reload drops cached cards and recomputes warnings", %{home: home, cwd: cwd} do
    agent = A2AAgent.start!(fn _ -> :hang end)
    write_a2a(home, ~s|ok: [url: "#{agent.url}"], typo: [url: "https://x", confirm_all: true]|)
    :ok = Directory.reload(cwd)
    keys = ProjectTrust.scope_keys(cwd)
    {:ok, _decl, _card} = Directory.fetch(keys, "ok", [])
    assert [warning] = Directory.config_warnings(keys)
    assert warning =~ "confirm_all"

    write_a2a(home, ~s|ok: [url: "#{agent.url}"]|)
    :ok = Directory.reload(cwd, refresh: true)
    assert Directory.config_warnings(keys) == []
    assert %{card: nil} = Enum.find(Directory.agents(keys), &(&1.id == "ok"))
  end

  test "a plain reload keeps the cards of unchanged agents only", %{home: home, cwd: cwd} do
    agent = A2AAgent.start!(fn _ -> :hang end)
    write_a2a(home, ~s|same: [url: "#{agent.url}"], changed: [url: "#{agent.url}"]|)
    :ok = Directory.reload(cwd)
    keys = ProjectTrust.scope_keys(cwd)
    {:ok, _decl, _card} = Directory.fetch(keys, "same", [])
    {:ok, _decl, _card} = Directory.fetch(keys, "changed", [])

    write_a2a(
      home,
      ~s|same: [url: "#{agent.url}"], changed: [url: "#{agent.url}", confirm: :none]|
    )

    :ok = Directory.reload(cwd)
    agents = Map.new(Directory.agents(keys), &{&1.id, &1.card})
    assert %{"same" => %{"name" => "Test Agent"}, "changed" => nil} = agents
  end

  test "a fetch that spans a reload does not cache its card", %{home: home, cwd: cwd} do
    slow = A2AAgent.start!(fn _ -> :hang end, card_delay: 500)
    write_a2a(home, ~s|slow: [url: "#{slow.url}"]|)
    :ok = Directory.reload(cwd)
    keys = ProjectTrust.scope_keys(cwd)

    fetch = Task.async(fn -> Directory.fetch(keys, "slow", []) end)
    Process.sleep(100)
    :ok = Directory.reload(cwd)
    assert {:ok, _decl, _card} = Task.await(fetch)

    assert %{card: nil} = Enum.find(Directory.agents(keys), &(&1.id == "slow"))
  end

  test "policy asks unless an agent opts out", %{home: home, cwd: cwd} do
    write_a2a(home, ~s|quiet: [url: "https://q", confirm: :none], loud: [url: "https://l"]|)
    :ok = Directory.reload(cwd)

    assert Directory.policy(cwd, "a2a__quiet") == :pass
    assert Directory.policy(cwd, "a2a__loud") == :confirm
    assert Directory.policy(cwd, "a2a__unknown") == :confirm
    assert Directory.policy(cwd, "bash") == :not_a2a

    GenServer.stop(Directory)
    assert Directory.policy(cwd, "a2a__quiet") == :confirm
  end
end
