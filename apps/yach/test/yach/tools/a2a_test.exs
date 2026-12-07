defmodule Yach.Tools.A2ATest do
  use Yach.DataCase, async: false

  @moduletag :tmp_dir
  @moduletag :capture_log

  alias Yach.A2A.Directory
  alias Yach.Test.A2AAgent
  alias Yach.Tools.A2A

  setup %{tmp_dir: tmp} do
    home = Path.join(tmp, "home")
    cwd = Path.join(tmp, "project")
    File.mkdir_p!(home)
    File.mkdir_p!(cwd)
    Supervisor.terminate_child(Yach.Supervisor, Directory)
    {:ok, pid} = GenServer.start(Directory, [home: home], name: Directory)

    on_exit(fn ->
      if Process.alive?(pid), do: GenServer.stop(pid)
      Supervisor.restart_child(Yach.Supervisor, Directory)
    end)

    %{home: home, cwd: cwd}
  end

  defp configure(home, cwd, agents) do
    File.mkdir_p!(Path.join(home, ".yach"))

    body =
      Enum.map_join(agents, ", ", fn {id, agent} -> ~s|#{id}: [url: "#{agent.url}"]| end)

    File.write!(Path.join(home, ".yach/a2a.exs"), "%{agents: [#{body}]}")
    :ok = Directory.reload(cwd)
  end

  defp context(cwd, ms \\ 10_000) do
    %{
      cwd: cwd,
      session_id: "s",
      tool_call_id: "c",
      server: self(),
      deadline_ms: System.monotonic_time(:millisecond) + ms
    }
  end

  defp task(state, extra \\ %{}),
    do: Map.merge(%{"id" => "t1", "contextId" => "c1", "status" => %{"state" => state}}, extra)

  defp done(text),
    do:
      task("TASK_STATE_COMPLETED", %{
        "artifacts" => [
          %{"artifactId" => "a", "name" => "answer", "parts" => [%{"text" => text}]}
        ]
      })

  test "the tool is registered only for scopes with agents", %{home: home, cwd: cwd} do
    refute Yach.Tools.A2A in Yach.Tools.builtins()
    refute "a2a" in Enum.map(Yach.Plugins.entries(cwd).tools, & &1.spec.name)

    configure(home, cwd, research: A2AAgent.start!(fn _ -> :hang end))
    assert "a2a" in Enum.map(Yach.Plugins.entries(cwd).tools, & &1.spec.name)

    configure(home, cwd, [])
    refute "a2a" in Enum.map(Yach.Plugins.entries(cwd).tools, & &1.spec.name)
  end

  test "list survives a slow agent", %{home: home, cwd: cwd} do
    healthy = A2AAgent.start!(fn _ -> :hang end)
    slow = A2AAgent.start!(fn _ -> :hang end, card_delay: 3_000)
    configure(home, cwd, healthy: healthy, slow: slow)

    {elapsed, {:ok, text}} =
      :timer.tc(fn -> A2A.call(%{"action" => "list"}, context(cwd, 1_200)) end, :millisecond)

    assert elapsed < 1_200
    assert text =~ "healthy (global): Test Agent, 1 skills"
    assert text =~ ~r/slow \(global\): .*timed out/
  end

  test "card shows the agent's skills", %{home: home, cwd: cwd} do
    configure(home, cwd, research: A2AAgent.start!(fn _ -> :hang end))

    assert {:ok, text} = A2A.call(%{"action" => "card", "agent" => "research"}, context(cwd))
    assert text =~ "Test Agent: Answers tests"
    assert text =~ "echo (Echo)"
  end

  test "send streams a task to completion", %{home: home, cwd: cwd} do
    agent =
      A2AAgent.start!(fn _ ->
        {:sse,
         [
           {:event, %{"task" => task("TASK_STATE_WORKING")}},
           {:event, %{"task" => done("forty-two")}}
         ]}
      end)

    configure(home, cwd, research: agent)

    assert {:ok, text} =
             A2A.call(
               %{"action" => "send", "agent" => "research", "message" => "answer?"},
               context(cwd)
             )

    assert text =~ "task t1 completed"
    assert text =~ "forty-two"

    assert [%{method: "SendStreamingMessage", params: %{"message" => message}}] =
             A2AAgent.requests(agent)

    assert %{"role" => "ROLE_USER", "parts" => [%{"text" => "answer?"}]} = message
    assert {:ok, _uuid} = Ecto.UUID.cast(message["messageId"])
  end

  test "a message reply is shown as text", %{home: home, cwd: cwd} do
    reply = %{"role" => "ROLE_AGENT", "parts" => [%{"text" => "hello there"}]}

    configure(home, cwd,
      research: A2AAgent.start!(fn _ -> {:sse, [{:event, %{"message" => reply}}]} end)
    )

    assert {:ok, "hello there"} =
             A2A.call(
               %{"action" => "send", "agent" => "research", "message" => "hi"},
               context(cwd)
             )
  end

  test "continues input-required", %{home: home, cwd: cwd} do
    agent =
      A2AAgent.start!(fn %{params: %{"message" => message}} ->
        if message["taskId"] == "t1" and message["contextId"] == "c1",
          do: {:sse, [{:event, %{"task" => done("large pizza")}}]},
          else: {:sse, [{:event, %{"task" => task("TASK_STATE_INPUT_REQUIRED")}}]}
      end)

    configure(home, cwd, pizza: agent)
    send = %{"action" => "send", "agent" => "pizza"}

    assert {:ok, first} = A2A.call(Map.put(send, "message", "order pizza"), context(cwd))
    assert first =~ "task t1 input_required"
    assert first =~ "context c1"

    args = Map.merge(send, %{"message" => "large", "task_id" => "t1", "context_id" => "c1"})
    assert {:ok, second} = A2A.call(args, context(cwd))
    assert second =~ "large pizza"
  end

  test "deadline returns task id", %{home: home, cwd: cwd} do
    agent =
      A2AAgent.start!(fn _ ->
        {:sse, [{:event, %{"task" => task("TASK_STATE_WORKING")}}, {:sleep, 2_500}]}
      end)

    configure(home, cwd, slow: agent)

    assert {:ok, text} =
             A2A.call(
               %{"action" => "send", "agent" => "slow", "message" => "go"},
               context(cwd, 2_600)
             )

    assert text =~ "task t1 working"
    assert text =~ "still working; call get with task_id t1"
    refute Enum.any?(A2AAgent.requests(agent), &(&1.method == "CancelTask"))
  end

  test "a stream that ends early says so", %{home: home, cwd: cwd} do
    configure(home, cwd,
      flaky:
        A2AAgent.start!(fn _ -> {:sse, [{:event, %{"task" => task("TASK_STATE_WORKING")}}]} end)
    )

    assert {:ok, text} =
             A2A.call(%{"action" => "send", "agent" => "flaky", "message" => "go"}, context(cwd))

    assert text =~ "stream ended early; call get with task_id t1"
  end

  test "an agent without streaming is polled until the task ends", %{home: home, cwd: cwd} do
    polls = :counters.new(1, [])

    agent =
      A2AAgent.start!(
        fn
          %{method: "SendMessage", params: %{"configuration" => %{"returnImmediately" => true}}} ->
            {:result, %{"task" => task("TASK_STATE_WORKING")}}

          %{method: "GetTask", params: %{"id" => "t1"}} ->
            :counters.add(polls, 1, 1)
            {:result, done("polled")}
        end,
        card: fn base -> Map.put(A2AAgent.card(base), "capabilities", %{"streaming" => false}) end
      )

    configure(home, cwd, plain: agent)

    assert {:ok, text} =
             A2A.call(%{"action" => "send", "agent" => "plain", "message" => "go"}, context(cwd))

    assert text =~ "polled"
    assert :counters.get(polls, 1) == 1
  end

  test "get, get with wait and cancel", %{home: home, cwd: cwd} do
    gets = :counters.new(1, [])

    agent =
      A2AAgent.start!(fn
        %{method: "GetTask"} ->
          :counters.add(gets, 1, 1)

          if :counters.get(gets, 1) < 3,
            do: {:result, task("TASK_STATE_WORKING")},
            else: {:result, done("finally")}

        %{method: "CancelTask", params: %{"id" => "t1"}} ->
          {:result, task("TASK_STATE_CANCELED")}
      end)

    configure(home, cwd, research: agent)
    get = %{"action" => "get", "agent" => "research", "task_id" => "t1"}

    assert {:ok, first} = A2A.call(get, context(cwd))
    assert first =~ "task t1 working"

    assert {:ok, waited} = A2A.call(Map.put(get, "wait", true), context(cwd))
    assert waited =~ "finally"

    assert {:ok, canceled} =
             A2A.call(
               %{"action" => "cancel", "agent" => "research", "task_id" => "t1"},
               context(cwd)
             )

    assert canceled =~ "task t1 canceled"
  end

  test "bad arguments get clear errors", %{home: home, cwd: cwd} do
    configure(home, cwd, research: A2AAgent.start!(fn _ -> :hang end))
    ctx = context(cwd)

    assert {:error, "missing agent"} = A2A.call(%{"action" => "card"}, ctx)

    assert {:error, "unknown agent nope"} =
             A2A.call(%{"action" => "card", "agent" => "nope"}, ctx)

    assert {:error, "missing message"} =
             A2A.call(%{"action" => "send", "agent" => "research"}, ctx)

    assert {:error, "missing task_id"} =
             A2A.call(%{"action" => "get", "agent" => "research"}, ctx)

    assert {:error, "unknown action fly"} = A2A.call(%{"action" => "fly"}, ctx)

    assert {:error, "background sends are not supported yet"} =
             A2A.call(
               %{
                 "action" => "send",
                 "agent" => "research",
                 "message" => "x",
                 "background" => true
               },
               ctx
             )
  end

  test "a stalled poll still returns the task id", %{home: home, cwd: cwd} do
    agent =
      A2AAgent.start!(
        fn
          %{method: "SendMessage"} -> {:result, %{"task" => task("TASK_STATE_WORKING")}}
          %{method: "GetTask"} -> :hang
        end,
        card: fn base -> Map.put(A2AAgent.card(base), "capabilities", %{"streaming" => false}) end
      )

    configure(home, cwd, plain: agent)

    assert {:ok, text} =
             A2A.call(
               %{"action" => "send", "agent" => "plain", "message" => "go"},
               context(cwd, 4_000)
             )

    assert text =~ "task t1 working"
    assert text =~ "could not check the task"
    assert text =~ "call get with task_id t1"
  end

  test "card and background checks need no usable interface", %{home: home, cwd: cwd} do
    rest_only =
      A2AAgent.start!(fn _ -> :hang end,
        card: fn base ->
          Map.put(A2AAgent.card(base), "supportedInterfaces", [
            %{
              "url" => base <> "/rest",
              "protocolBinding" => "HTTP+JSON",
              "protocolVersion" => "1.0"
            }
          ])
        end
      )

    File.mkdir_p!(Path.join(home, ".yach"))

    File.write!(
      Path.join(home, ".yach/a2a.exs"),
      ~s|%{agents: [rest: [url: "#{rest_only.url}"], gone: [url: "http://127.0.0.1:1"]]}|
    )

    :ok = Directory.reload(cwd)

    assert {:ok, card} = A2A.call(%{"action" => "card", "agent" => "rest"}, context(cwd))
    assert card =~ "Test Agent"

    assert {:error, "background sends are not supported yet"} =
             A2A.call(
               %{"action" => "send", "agent" => "gone", "message" => "x", "background" => true},
               context(cwd)
             )
  end

  test "a short deadline still leaves time to call the agent", %{home: home, cwd: cwd} do
    agent =
      A2AAgent.start!(fn %{method: "CancelTask"} -> {:result, task("TASK_STATE_CANCELED")} end)

    configure(home, cwd, research: agent)

    assert {:ok, text} =
             A2A.call(
               %{"action" => "cancel", "agent" => "research", "task_id" => "t1"},
               context(cwd, 1_500)
             )

    assert text =~ "canceled"
  end

  test "call_timeout caps a send", %{home: home, cwd: cwd} do
    agent =
      A2AAgent.start!(fn _ ->
        {:sse, [{:event, %{"task" => task("TASK_STATE_WORKING")}}, {:sleep, 2_000}]}
      end)

    File.mkdir_p!(Path.join(home, ".yach"))

    File.write!(
      Path.join(home, ".yach/a2a.exs"),
      ~s|%{agents: [quick: [url: "#{agent.url}", call_timeout: 300]]}|
    )

    :ok = Directory.reload(cwd)

    {elapsed, {:ok, text}} =
      :timer.tc(
        fn ->
          A2A.call(%{"action" => "send", "agent" => "quick", "message" => "go"}, context(cwd))
        end,
        :millisecond
      )

    assert text =~ "still working"
    assert elapsed < 1_500
  end
end
