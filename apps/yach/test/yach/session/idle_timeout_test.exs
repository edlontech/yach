defmodule Yach.Session.IdleTimeoutTest do
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Session.Registry
  alias Yach.Sessions
  alias Yach.Team

  @moduletag :tmp_dir
  @timeout 200

  setup %{tmp_dir: cwd} do
    Mimic.set_mimic_global()
    File.mkdir_p!(Path.join(cwd, ".yach/agents"))
    File.write!(Path.join(cwd, ".yach/plugins.exs"), "%{plugins: []}")
    :ok = Yach.ProjectTrust.grant(cwd)
    write_agent(cwd, "engineer", "allowed_subagents: scout\n")
    write_agent(cwd, "scout", "")
    stub_model()
    %{cwd: cwd}
  end

  defp write_agent(cwd, name, extra) do
    File.write!(
      Path.join(cwd, ".yach/agents/#{name}.md"),
      "---\nname: #{name}\ndescription: The #{name} agent\n#{extra}---\nYou are #{name}.\n"
    )
  end

  defp idle_timeout(ms) do
    previous = Application.fetch_env!(:yach, Yach.Team)
    Application.put_env(:yach, Yach.Team, Keyword.put(previous, :idle_timeout, ms))
    on_exit(fn -> Application.put_env(:yach, Yach.Team, previous) end)
  end

  defp start_root(cwd) do
    {:ok, id} = Sessions.start(model: "fake:m", cwd: cwd)
    on_exit(fn -> Sessions.stop(id) end)
    id
  end

  # Requests whose last message ends with "block" wait for `:go`.
  defp stub_model do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      last = List.last(messages)

      if is_binary(last.content) and String.ends_with?(last.content, "block") do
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

  defp spawn_settled(caller, agent) do
    {:ok, handle} = Team.spawn(caller, agent, "work")
    {:ok, [%{status: :done}]} = Team.wait(caller, [handle], 5_000)
    id = child_id(caller, handle)
    wait_until(fn -> Session.status(id) == :idle end)
    id
  end

  defp child_id(caller, handle),
    do: Enum.find_value(Team.roster(caller), &(&1.handle == handle && &1.session_id))

  defp status(root, id),
    do: Enum.find_value(Team.roster(root), &(&1.session_id == id && &1.status))

  defp monitor(id), do: Process.monitor(Registry.whereis({:supervisor, id}))

  defp running?(id), do: Registry.whereis({:supervisor, id}) != nil

  defp status_call_queued?(server) do
    {:messages, messages} = Process.info(server, :messages)
    Enum.any?(messages, &match?({:"$gen_call", _from, :status}, &1))
  end

  defp results(id) do
    for row <- Session.history(id), result = row.message.metadata["agent_result"], do: result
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

  test "stops an idle agent after its timeout", %{cwd: cwd} do
    idle_timeout(@timeout)
    root = start_root(cwd)
    {:ok, "engineer-1"} = Team.spawn(root, "engineer", "work")
    engineer = child_id(root, "engineer-1")
    ref = monitor(engineer)
    wait_until(fn -> results(root) != [] end)

    assert_receive {:DOWN, ^ref, :process, _, _}, @timeout * 3
    assert Registry.whereis({:supervisor, engineer}) == nil
    assert status(root, engineer) == :stopped
    wait_until(fn -> Session.status(root) == :idle end)
    assert [%{"handle" => "engineer-1", "status" => "done"}] = results(root)

    assert {:ok, ^engineer} = Sessions.resume(engineer)
    wait_until(fn -> status(root, engineer) == :idle end)
  end

  test "never stops the root", %{cwd: cwd} do
    idle_timeout(@timeout)
    root = start_root(cwd)
    assert [] = Team.roster(root)
    Process.sleep(@timeout * 2)
    assert running?(root)
  end

  test "uses the lower of config and frontmatter", %{cwd: cwd} do
    write_agent(cwd, "slow", "idle_timeout: 1h\n")
    write_agent(cwd, "quick", "idle_timeout: 1s\n")
    idle_timeout(@timeout)
    root = start_root(cwd)
    slow = spawn_settled(root, "slow")
    ref = monitor(slow)
    assert_receive {:DOWN, ^ref, :process, _, _}, @timeout * 3

    idle_timeout(:timer.minutes(30))
    quick = spawn_settled(root, "quick")
    ref = monitor(quick)
    refute_receive {:DOWN, ^ref, :process, _, _}, 500
    assert_receive {:DOWN, ^ref, :process, _, _}, 1_500
  end

  test "rearms after a wake", %{cwd: cwd} do
    idle_timeout(@timeout)
    root = start_root(cwd)
    engineer = spawn_settled(root, "engineer")
    ref = monitor(engineer)

    :ok = Team.send(root, "engineer-1", "block")
    assert_receive {:blocked, request}
    refute_receive {:DOWN, ^ref, :process, _, _}, @timeout * 2

    woken_at = System.monotonic_time(:millisecond)
    send(request, :go)
    assert_receive {:DOWN, ^ref, :process, _, _}, @timeout * 5
    assert System.monotonic_time(:millisecond) - woken_at >= @timeout
  end

  test "keeps an idle parent while a child works", %{cwd: cwd} do
    idle_timeout(@timeout)
    root = start_root(cwd)
    engineer = spawn_settled(root, "engineer")
    {:ok, "scout-1"} = Team.spawn(engineer, "scout", "block")
    assert_receive {:blocked, request}
    scout = child_id(root, "scout-1")
    refs = %{monitor(scout) => :scout, monitor(engineer) => :engineer}

    Process.sleep(@timeout * 2)
    assert running?(engineer) and running?(scout)

    send(request, :go)

    downs =
      for _ <- 1..2 do
        receive do
          {:DOWN, ref, :process, _, _} -> Map.fetch!(refs, ref)
        after
          @timeout * 5 -> flunk("agent never stopped")
        end
      end

    assert downs == [:scout, :engineer]
  end

  test "keeps an idle agent while its background job runs", %{cwd: cwd} do
    File.write!(Path.join(cwd, ".yach/plugins.exs"), "%{plugins: [], safety: false}")
    owner = self()

    job = %Sycophant.ToolCall{
      id: "job",
      name: "bash",
      arguments: %{
        "command" => "while [ ! -f release ]; do sleep 0.02; done",
        "background" => true
      }
    }

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      calls = if List.last(messages).content == "start a job", do: [job], else: []
      if calls == [], do: send(owner, {:answered, List.last(messages).content})
      assistant = %Sycophant.Message{role: :assistant, content: "ok", tool_calls: calls}

      {:ok,
       %Sycophant.Response{
         model: model,
         text: "ok",
         tool_calls: calls,
         finish_reason: if(calls == [], do: :stop, else: :tool_use),
         usage: %Sycophant.Usage{input_tokens: 1, output_tokens: 1},
         context: %Sycophant.Context{messages: messages ++ [assistant]}
       }}
    end)

    idle_timeout(@timeout)
    root = start_root(cwd)
    {:ok, "engineer-1"} = Team.spawn(root, "engineer", "start a job")
    engineer = child_id(root, "engineer-1")
    ref = monitor(engineer)
    assert {:ok, [%{status: :done}]} = Team.wait(root, ["engineer-1"], 5_000)

    refute_receive {:DOWN, ^ref, :process, _, _}, @timeout * 3
    File.write!(Path.join(cwd, "release"), "")
    assert_receive {:answered, "[job j1 finished: exit 0]" <> _}, 2_000
    assert_receive {:DOWN, ^ref, :process, _, _}, @timeout * 5
  end

  test "a message waking an agent as it expires is not lost", %{cwd: cwd} do
    root = start_root(cwd)
    engineer = spawn_settled(root, "engineer")
    server = Registry.whereis({:server, engineer})
    :ok = Session.subscribe(engineer)

    :ok = :sys.suspend(server)
    assert :ok = Team.send(root, "engineer-1", "hi")
    GenServer.cast(Registry.whereis({:team, root}), {:idle_expired, engineer})
    wait_until(fn -> status_call_queued?(server) end)
    :ok = :sys.resume(server)

    assert_receive %Yach.Event{type: :turn_started, session_id: ^engineer}
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^engineer}
    assert running?(engineer)
    settle_session(engineer)
  end

  test "survives a member dying during the expiry check", %{cwd: cwd} do
    root = start_root(cwd)
    engineer = spawn_settled(root, "engineer")
    server = Registry.whereis({:server, engineer})
    team = Registry.whereis({:team, root})
    ref = Process.monitor(team)

    :ok = :sys.suspend(server)
    GenServer.cast(team, {:idle_expired, engineer})
    wait_until(fn -> status_call_queued?(server) end)
    Process.exit(server, :kill)

    refute_receive {:DOWN, ^ref, :process, _, _}, 300
    assert status(root, engineer) != :stopped
  end

  test "ignores an expiry once the agent is busy again", %{cwd: cwd} do
    root = start_root(cwd)
    {:ok, "engineer-1"} = Team.spawn(root, "engineer", "block")
    assert_receive {:blocked, request}
    engineer = child_id(root, "engineer-1")

    GenServer.cast(Registry.whereis({:team, root}), {:idle_expired, engineer})
    assert status(root, engineer) != :stopped
    assert running?(engineer)

    send(request, :go)
    assert {:ok, [%{status: :done}]} = Team.wait(root, ["engineer-1"], 5_000)
  end
end
