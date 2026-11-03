defmodule Yach.TeamSlotsTest do
  use Yach.DataCase

  alias Yach.Event
  alias Yach.Session
  alias Yach.Session.Registry
  alias Yach.Sessions
  alias Yach.Team

  @moduletag :tmp_dir

  @ask %Sycophant.ToolCall{
    id: "q1",
    name: "ask_user_question",
    arguments: %{
      "questions" => [
        %{
          "question" => "Which database?",
          "header" => "DB",
          "options" => [
            %{"label" => "Postgres", "description" => "Managed"},
            %{"label" => "SQLite", "description" => "Zero ops"}
          ]
        }
      ]
    }
  }

  setup %{tmp_dir: cwd} do
    Mimic.set_mimic_global()
    File.mkdir_p!(Path.join(cwd, ".yach/agents"))
    File.write!(Path.join(cwd, ".yach/plugins.exs"), "%{plugins: []}")
    :ok = Yach.ProjectTrust.grant(cwd)
    write_agent(cwd, "engineer", "allowed_subagents: scout\n")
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

  # A request whose last message starts with "block" reports
  # `{:blocked, text, pid}` and waits for `:go`; everything else answers "ok".
  defp stub_model do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      with %{role: :user, content: "block" <> _ = text} <- List.last(messages) do
        send(owner, {:blocked, text, self()})
        receive do: (:go -> :ok)
      end

      calls =
        case List.last(messages) do
          %{role: :user, content: "ask"} -> [@ask]
          _other -> []
        end

      {:ok,
       %Sycophant.Response{
         model: model,
         text: "ok",
         tool_calls: calls,
         finish_reason: :stop,
         usage: %Sycophant.Usage{input_tokens: 3, output_tokens: 2, total_cost: 0.01},
         context: %Sycophant.Context{
           messages:
             messages ++
               [%Sycophant.Message{role: :assistant, content: "ok", tool_calls: calls}]
         }
       }}
    end)
  end

  defp generating(limit) do
    Yach.SettingsHelper.put_settings([{"team.generating", to_string(limit)}])
  end

  defp start_root(cwd) do
    {:ok, id} = Sessions.start(model: "fake:m", cwd: cwd)
    on_exit(fn -> Sessions.stop(id) end)
    id
  end

  defp child_id(root, handle),
    do: Enum.find_value(Team.roster(root), &(&1.handle == handle && &1.session_id))

  defp status_of(root, handle),
    do: Enum.find_value(Team.roster(root), &(&1.handle == handle && &1.status))

  test "queues the fifth generating agent", %{tmp_dir: cwd} do
    root = start_root(cwd)
    for n <- 1..5, do: assert({:ok, _} = Team.spawn(root, "scout", "block #{n}"))

    wait_until(fn -> Enum.any?(Team.roster(root), &(&1.status == :waiting_slot)) end)
    held = for _ <- 1..4, do: blocked()
    refute_received {:blocked, _, _}

    assert [%{handle: waiting}] = Enum.filter(Team.roster(root), &(&1.status == :waiting_slot))
    send(hd(held), :go)

    assert_receive {:blocked, "block " <> n, fifth}
    assert waiting == "scout-#{n}"
    assert status_of(root, waiting) == :generating
    for pid <- [fifth | tl(held)], do: send(pid, :go)
    settle(root)
  end

  test "a cancelled waiter never gets a slot and a killed holder frees its slot", %{
    tmp_dir: cwd
  } do
    generating(1)
    root = start_root(cwd)
    assert {:ok, "scout-1"} = Team.spawn(root, "scout", "block a")
    assert_receive {:blocked, "block a", holder}
    assert {:ok, "scout-2"} = Team.spawn(root, "scout", "block b")
    assert {:ok, "scout-3"} = Team.spawn(root, "scout", "block c")
    wait_until(fn -> status_of(root, "scout-3") == :waiting_slot end)

    cancelled = child_id(root, "scout-2")
    Session.subscribe(cancelled)
    assert :ok = Session.cancel(cancelled)
    assert_receive %Event{type: :turn_finished, data: %{outcome: :cancelled}}
    wait_until(fn -> status_of(root, "scout-2") == :idle end)

    Process.exit(holder, :kill)
    assert_receive {:blocked, "block c", third}
    refute_received {:blocked, "block b", _}
    send(third, :go)
    settle(root)
  end

  test "recovers slots after a team restart", %{tmp_dir: cwd} do
    generating(1)
    root = start_root(cwd)
    assert {:ok, _} = Team.spawn(root, "scout", "block a")
    assert_receive {:blocked, "block a", holder}
    assert {:ok, _} = Team.spawn(root, "scout", "block b")
    wait_until(fn -> status_of(root, "scout-2") == :waiting_slot end)

    team = Registry.whereis({:team, root})
    ref = Process.monitor(team)
    Process.exit(team, :kill)
    assert_receive {:DOWN, ^ref, :process, ^team, :killed}

    assert_receive {:blocked, "block b", second}
    assert {:ok, _} = Team.spawn(root, "scout", "block c")
    wait_until(fn -> status_of(root, "scout-3") == :waiting_slot end)
    send(second, :go)
    assert_receive {:blocked, "block c", third}
    for pid <- [holder, third], do: send(pid, :go)
    settle(root)
  end

  test "cancels descendants' turns", %{tmp_dir: cwd} do
    root = start_root(cwd)
    assert :ok = Session.prompt(root, "block root")
    assert_receive {:blocked, "block root", _root_request}
    assert {:ok, "engineer-1"} = Team.spawn(root, "engineer", "block engineer")
    assert_receive {:blocked, "block engineer", _}
    engineer = child_id(root, "engineer-1")
    assert {:ok, "scout-1"} = Team.spawn(engineer, "scout", "block scout")
    assert_receive {:blocked, "block scout", _}
    scout = child_id(root, "scout-1")
    for id <- [engineer, scout], do: Session.subscribe(id)

    assert :ok = Session.cancel(root)

    for id <- [engineer, scout] do
      assert_receive %Event{type: :turn_finished, session_id: ^id, data: %{outcome: :cancelled}}
    end

    wait_until(fn -> agent_results(root) != [] end)
    settle(root)
    assert agent_results(root) == [%{"handle" => "engineer-1", "status" => "cancelled"}]
    assert Session.status(engineer) == :idle
    assert Session.status(scout) == :idle
    refute_received %Event{type: :turn_started, session_id: ^engineer}
    assert agent_results(engineer) == []
  end

  test "a quiet agent whose cancel ended no turn reports a later cancel", %{tmp_dir: cwd} do
    root = start_root(cwd)
    assert {:ok, "engineer-1"} = Team.spawn(root, "engineer", "block engineer")
    assert_receive {:blocked, "block engineer", _}
    engineer = child_id(root, "engineer-1")
    assert {:ok, "scout-1"} = Team.spawn(engineer, "scout", "block scout")
    assert_receive {:blocked, "block scout", _}
    scout = child_id(root, "scout-1")
    Session.subscribe(scout)

    # An idle scout still marked awaiting: its turn ends unreported, then the
    # flag is set back.
    team = Registry.whereis({:team, root})
    :sys.replace_state(team, &put_in(&1.members[scout].awaiting?, false))
    assert :ok = Session.cancel(scout)
    wait_until(fn -> Session.status(scout) == :idle end)
    :sys.replace_state(team, &put_in(&1.members[scout].awaiting?, true))

    assert :ok = Team.cancel_descendants(root)
    wait_until(fn -> agent_results(root) != [] end)
    wait_until(fn -> Session.status(engineer) == :idle end)

    assert :ok = Session.prompt(scout, "block again")
    assert_receive {:blocked, "block again", _}
    assert :ok = Session.cancel(scout)

    wait_until(fn -> agent_results(engineer) != [] end)
    assert agent_results(engineer) == [%{"handle" => "scout-1", "status" => "cancelled"}]
    settle(root)
  end

  test "shows the team in the root's agents widget", %{tmp_dir: cwd} do
    root = start_root(cwd)
    Session.subscribe(root)
    assert {:ok, "scout-1"} = Team.spawn(root, "scout", "work")
    assert {:ok, "scout-2"} = Team.spawn(root, "scout", "work")
    settle(root)

    assert %{"scout-1" => usage} = Map.new(Team.roster(root), &{&1.handle, &1.usage})
    assert %{cost: cost, input_tokens: input, output_tokens: 2} = usage
    assert input > 0
    assert_in_delta cost, 0.01, 1.0e-9

    wait_until(fn ->
      Session.widgets(root)[{"core", "agents"}] ==
        [
          %{handle: "scout-1", color: nil, text: "idle $0.0100"},
          %{handle: "scout-2", color: nil, text: "idle $0.0100"}
        ]
    end)

    assert :ok = Team.stop(root, "scout-1")

    wait_until(fn ->
      Session.widgets(root)[{"core", "agents"}] ==
        [%{handle: "scout-2", color: nil, text: "idle $0.0100"}]
    end)

    assert :ok = Team.stop(root, "scout-2")
    assert_receive %Event{type: :ui_widget, data: %{source: "core", key: "agents", lines: nil}}
    refute Map.has_key?(Session.widgets(root), {"core", "agents"})
  end

  test "the agents widget carries the agent's color across a team restart", %{tmp_dir: cwd} do
    write_agent(cwd, "painter", "color: \"#ff8800\"\n")
    root = start_root(cwd)
    assert {:ok, "painter-1"} = Team.spawn(root, "painter", "work")
    settle(root)

    line = %{handle: "painter-1", color: "#ff8800", text: "idle $0.0100"}
    wait_until(fn -> Session.widgets(root)[{"core", "agents"}] == [line] end)

    team = Registry.whereis({:team, root})
    Process.exit(team, :kill)
    wait_until(fn -> Registry.whereis({:team, root}) not in [nil, team] end)

    restored = :sys.get_state(Registry.whereis({:team, root}))
    assert restored.members[child_id(root, "painter-1")].color == "#ff8800"
  end

  test "labels an agent with an open dialog as asking", %{tmp_dir: cwd} do
    root = start_root(cwd)
    Session.subscribe(root)
    {:ok, _client} = Session.attach_client(root)
    assert {:ok, "scout-1"} = Team.spawn(root, "scout", "ask")

    assert_receive %Event{type: :ui_request, session_id: ^root, data: request}, 2_000
    assert %{agent: "scout-1"} = request
    wait_until(fn -> status_of(root, "scout-1") == :asking end)

    :ok = Session.ui_reply(root, request.request_id, {:ok, ["Postgres"]})
    wait_until(fn -> status_of(root, "scout-1") not in [:asking, :running_tools] end)
    settle(root)
  end

  test "the root never takes a slot", %{tmp_dir: cwd} do
    generating(1)
    root = start_root(cwd)
    Session.subscribe(root)
    assert {:ok, _} = Team.spawn(root, "scout", "block a")
    assert_receive {:blocked, "block a", holder}

    assert :ok = Session.prompt(root, "hello")
    assert_receive %Event{type: :turn_finished, session_id: ^root, data: %{outcome: :completed}}
    send(holder, :go)
    settle(root)
  end

  defp agent_results(id),
    do: for(%{message: %{metadata: %{"agent_result" => r}}} <- Session.history(id), do: r)

  defp settle(root) do
    wait_until(fn ->
      team = :sys.get_state(Registry.whereis({:team, root}))

      Enum.all?(Map.values(team.members), &(&1.status in [:idle, :stopped] and not &1.awaiting?)) and
        Session.status(root) == :idle
    end)
  end

  defp blocked do
    assert_receive {:blocked, _text, pid}
    pid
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
