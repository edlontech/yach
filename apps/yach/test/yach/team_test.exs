defmodule Yach.TeamTest do
  use Yach.DataCase

  alias Yach.Error.Invalid.AgentLimit
  alias Yach.Error.Invalid.AgentNotFound
  alias Yach.Session
  alias Yach.Session.Registry
  alias Yach.Sessions
  alias Yach.Team
  alias Yach.Tools.Agents

  @moduletag :tmp_dir

  setup %{tmp_dir: cwd} do
    Mimic.set_mimic_global()
    File.mkdir_p!(Path.join(cwd, ".yach/agents"))
    File.write!(Path.join(cwd, ".yach/plugins.exs"), "%{plugins: []}")
    :ok = Yach.ProjectTrust.grant(cwd)
    write_agent(cwd, "engineer", "allowed_subagents: engineer, scout\n")
    write_agent(cwd, "scout", "")
    stub_model()
    :ok
  end

  defp write_agent(cwd, name, extra) do
    File.write!(
      Path.join(cwd, ".yach/agents/#{name}.md"),
      "---\nname: #{name}\ndescription: The #{name} agent\n#{extra}---\nYou are #{name}.\n"
    )
  end

  # Tasks starting with "block" wait for `:go`; everything else answers "ok".
  defp stub_model do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      with %{role: :user, content: "block" <> _} <- List.last(messages) do
        send(owner, {:blocked, self()})
        receive do: (:go -> :ok)
      end

      {:ok,
       %Sycophant.Response{
         model: model,
         text: "ok",
         finish_reason: :stop,
         usage: %Sycophant.Usage{input_tokens: 1, output_tokens: 1},
         context: %Sycophant.Context{messages: messages ++ [Sycophant.Message.assistant("ok")]}
       }}
    end)
  end

  defp start_root(cwd) do
    {:ok, id} = Sessions.start(model: "fake:m", cwd: cwd)
    on_exit(fn -> Sessions.stop(id) end)
    id
  end

  defp child_id(root, handle),
    do: Enum.find_value(Team.roster(root), &(&1.handle == handle && &1.session_id))

  test "assigns distinct handles to concurrent spawns", %{tmp_dir: cwd} do
    root = start_root(cwd)

    handles =
      for _ <- 1..2 do
        Task.async(fn -> Team.spawn(root, "engineer", "work") end)
      end
      |> Task.await_many()
      |> Enum.map(fn {:ok, handle} -> handle end)

    assert Enum.sort(handles) == ["engineer-1", "engineer-2"]
    settle(root)
  end

  test "a failed start does not block later spawns of that agent", %{tmp_dir: cwd} do
    root = start_root(cwd)
    assert [] = Team.roster(root)

    {:ok, _stray} =
      Yach.Store.insert_session(%{
        id: Ecto.UUID.generate(),
        root_session_id: root,
        team_id: root,
        parent_session_id: root,
        agent: "engineer",
        handle: "engineer-1",
        model: "fake:m",
        cwd: cwd
      })

    assert {:error, %Ecto.Changeset{}} = Team.spawn(root, "engineer", "work")
    assert {:ok, "engineer-2"} = Team.spawn(root, "engineer", "work")
    settle(root)
  end

  test "a task the child refuses is an error, not a team crash", %{tmp_dir: cwd} do
    root = start_root(cwd)
    busy = %Yach.Error.Invalid.SessionBusy{session_id: "x"}
    Mimic.stub(Session, :prompt, fn _id, _task -> {:error, busy} end)

    assert {:error, ^busy} = Team.spawn(root, "scout", "work")
    team = Registry.whereis({:team, root})
    assert is_pid(team)
    assert {:error, ^busy} = Team.spawn(root, "scout", "work")
    assert Registry.whereis({:team, root}) == team
    assert Team.roster(root) == []

    child = Enum.find(Yach.Store.list_team(root), & &1.handle)
    assert Registry.whereis({:supervisor, child.id}) == nil
  end

  test "refuses spawns beyond depth, live cap and allowed agents", %{tmp_dir: cwd} do
    root = start_root(cwd)

    assert {:error, %AgentNotFound{name: "ghost"}} = Team.spawn(root, "ghost", "work")

    assert {:ok, "engineer-1"} = Team.spawn(root, "engineer", "work")
    level2 = child_id(root, "engineer-1")
    assert {:ok, "engineer-2"} = Team.spawn(level2, "engineer", "work")
    level3 = child_id(root, "engineer-2")
    assert {:error, %AgentLimit{reason: :depth}} = Team.spawn(level3, "engineer", "work")

    assert {:ok, "scout-1"} = Team.spawn(level2, "scout", "work")
    scout = child_id(root, "scout-1")
    assert {:error, %AgentLimit{reason: :not_allowed}} = Team.spawn(scout, "engineer", "work")

    for n <- 4..8, do: assert({:ok, _} = Team.spawn(root, "scout", "work #{n}"))
    assert length(Team.roster(root)) == 8
    assert {:error, %AgentLimit{reason: :live}} = Team.spawn(root, "scout", "work")
    settle(root)
  end

  test "refuses an agent that needs workspace isolation", %{tmp_dir: cwd} do
    write_agent(cwd, "builder", "isolation: workspace\n")
    root = start_root(cwd)

    assert {:error, %AgentLimit{reason: :isolation_unavailable}} =
             Team.spawn(root, "builder", "work")

    assert Team.roster(root) == []
    assert {:ok, "engineer-1"} = Team.spawn(root, "engineer", "work")
    settle(root)
  end

  test "stops descendants when the root stops", %{tmp_dir: cwd} do
    owner = self()
    handler = "team-stop-#{System.unique_integer()}"

    :telemetry.attach(
      handler,
      [:yach, :session, :stop],
      fn _event, _measurements, %{session_id: id}, _config -> send(owner, {:stopped, id}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    root = start_root(cwd)
    assert {:ok, "engineer-1"} = Team.spawn(root, "engineer", "work")
    engineer = child_id(root, "engineer-1")
    assert {:ok, "scout-1"} = Team.spawn(engineer, "scout", "work")
    scout = child_id(root, "scout-1")
    team = Registry.whereis({:team, root})
    ref = Process.monitor(team)
    settle(root)

    :ok = Sessions.stop(root)

    assert_receive {:DOWN, ^ref, :process, ^team, :normal}
    assert stopped() == [root, scout, engineer]
    for id <- [root, engineer, scout], do: assert(Registry.whereis({:supervisor, id}) == nil)
  end

  test "stop targets only the caller's descendants", %{tmp_dir: cwd} do
    root = start_root(cwd)
    assert {:ok, "engineer-1"} = Team.spawn(root, "engineer", "work")
    assert {:ok, "engineer-2"} = Team.spawn(root, "engineer", "work")
    first = child_id(root, "engineer-1")
    settle(root)
    assert %{team_id: ^root, parent_session_id: ^root, handle: "engineer-1"} = Session.info(first)

    assert {:error, :unknown} = Team.stop(first, "engineer-2")
    assert {:error, "unknown agent engineer-2"} = Team.wait(first, ["engineer-2"], 100)
    assert :ok = Team.stop(root, "engineer-1")
    assert Registry.whereis({:supervisor, first}) == nil
    assert [%{handle: "engineer-1", status: :stopped}, %{status: status}] = Team.roster(root)
    assert status != :stopped
  end

  test "log reads a descendant's chat log, running or finished", %{tmp_dir: cwd} do
    root = start_root(cwd)
    log = &Agents.call(Map.merge(%{"action" => "log", "handle" => &2}, &3), %{session_id: &1})

    assert {:ok, "engineer-1"} = Team.spawn(root, "engineer", "block engineer")
    assert_receive {:blocked, model}
    assert {:ok, "[user]\nblock engineer"} = log.(root, "engineer-1", %{})

    send(model, :go)
    assert {:ok, [%{status: :done}]} = Team.wait(root, ["engineer-1"], 1_000)

    assert {:ok, text} = log.(root, "engineer-1", %{})
    assert text =~ "[user]\nblock engineer"
    assert text =~ "[assistant]\nok"
    assert {:ok, "[assistant]\nok"} = log.(root, "engineer-1", %{"last" => 1})
    assert {:error, "last must be a positive integer"} = log.(root, "engineer-1", %{"last" => 0})

    assert {:ok, "scout-1"} = Team.spawn(root, "scout", "work")
    settle(root)
    engineer = child_id(root, "engineer-1")
    assert {:error, "unknown agent scout-1"} = log.(engineer, "scout-1", %{})
    assert {:error, "unknown agent nobody"} = log.(root, "nobody", %{})
  end

  test "wait returns an undelivered result unmarked, then marks it delivered", %{tmp_dir: cwd} do
    root = start_root(cwd)
    assert {:ok, "engineer-1"} = Team.spawn(root, "engineer", "block engineer")
    assert_receive {:blocked, _}
    engineer = child_id(root, "engineer-1")
    assert {:ok, "scout-1"} = Team.spawn(engineer, "scout", "block scout")
    assert_receive {:blocked, _}

    assert :ok = Team.stop(root, "engineer-1")

    assert {:ok, [%{handle: "scout-1", status: :cancelled, text: text}]} =
             Team.wait(root, ["scout-1"], 1_000)

    assert text == "stopped before finishing its task"

    assert {:ok, [%{text: "[already delivered]\nstopped before finishing its task"}]} =
             Team.wait(root, ["scout-1"], 1_000)
  end

  test "a restarted team keeps its members and reports their results", %{tmp_dir: cwd} do
    root = start_root(cwd)
    Session.subscribe(root)
    assert {:ok, "engineer-1"} = Team.spawn(root, "engineer", "block")
    assert_receive {:blocked, child}

    team = Registry.whereis({:team, root})
    ref = Process.monitor(team)
    Process.exit(team, :kill)
    assert_receive {:DOWN, ^ref, :process, ^team, :killed}
    wait_until(fn -> Registry.whereis({:team, root}) not in [nil, team] end)

    assert [%{handle: "engineer-1", parent: :root, status: :generating}] = Team.roster(root)
    send(child, :go)

    assert_receive %Yach.Event{type: :turn_started, session_id: ^root}
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^root}

    assert Enum.any?(
             Session.history(root),
             &(&1.message.metadata["agent_result"] == %{
                 "handle" => "engineer-1",
                 "status" => "done"
               })
           )
  end

  defp settle(root) do
    wait_until(fn ->
      Enum.all?(Team.roster(root), &(&1.status == :idle)) and Session.status(root) == :idle
    end)
  end

  defp stopped do
    receive do
      {:stopped, id} -> [id | stopped()]
    after
      0 -> []
    end
  end

  defp wait_until(check, tries \\ 150) do
    cond do
      check.() ->
        :ok

      tries == 0 ->
        flunk("condition never held")

      true ->
        Process.sleep(20)
        wait_until(check, tries - 1)
    end
  end
end
