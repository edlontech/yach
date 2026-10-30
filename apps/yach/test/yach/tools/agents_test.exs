defmodule Yach.Tools.AgentsTest do
  use ExUnit.Case, async: true
  use Mimic

  alias Yach.Team
  alias Yach.Tools.Agents

  test "sends to parent and handles and preserves loop guard errors" do
    for {to, target, result, expected} <- [
          {"parent", :parent, :ok, {:ok, "sent to parent"}},
          {"reviewer-1", "reviewer-1", :ok, {:ok, "sent to reviewer-1"}},
          {"root", "root", {:error, "loop guard: send limit"}, {:error, "loop guard: send limit"}}
        ] do
      expect(Team, :send, fn "child", ^target, "hello" -> result end)

      assert Agents.call(%{"action" => "send", "to" => to, "text" => "hello"}, %{
               session_id: "child"
             }) == expected
    end
  end

  test "posts to the team and preserves errors" do
    expect(Team, :post, fn "child", "hello" -> :ok end)

    assert {:ok, "posted to the team"} =
             Agents.call(%{"action" => "post", "text" => "hello"}, %{session_id: "child"})

    expect(Team, :post, fn "child", "hello" -> {:error, "loop guard: send limit"} end)

    assert {:error, "loop guard: send limit"} =
             Agents.call(%{"action" => "post", "text" => "hello"}, %{session_id: "child"})
  end

  test "rejects missing and non-binary messaging fields without calling the team" do
    reject(Team, :send, 3)
    reject(Team, :post, 2)

    for args <- [
          %{},
          %{"to" => "root"},
          %{"text" => "hello"},
          %{"to" => nil, "text" => "hello"},
          %{"to" => 1, "text" => "hello"},
          %{"to" => "root", "text" => []}
        ] do
      assert {:error, "missing to or text"} = Agents.call(Map.put(args, "action", "send"), %{})
    end

    for args <- [%{}, %{"text" => nil}, %{"text" => 1}] do
      assert {:error, "missing text"} = Agents.call(Map.put(args, "action", "post"), %{})
    end
  end

  test "spawns with fresh or forked context" do
    for {input, expected} <- [{%{}, :fresh}, {%{"context" => "fork"}, :fork}] do
      expect(Team, :spawn, fn "root", "engineer", "fix the flaky test", opts ->
        assert opts == [context: expected]
        {:ok, "engineer-1"}
      end)

      assert {:ok, "spawned engineer-1"} =
               Agents.call(
                 Map.merge(
                   %{"action" => "spawn", "agent" => "engineer", "task" => "fix the flaky test"},
                   input
                 ),
                 %{session_id: "root", server: self(), tool_call_id: "c1"}
               )
    end
  end

  test "renders spawn errors, including all cap reasons and other failures" do
    errors = [
      {%Yach.Error.Invalid.AgentNotFound{name: "missing"}, "Agent not found: missing"},
      {%Yach.Error.Invalid.AgentLimit{reason: :depth}, "maximum depth"},
      {%Yach.Error.Invalid.AgentLimit{reason: :live}, "maximum of agents"},
      {%Yach.Error.Invalid.AgentLimit{reason: :not_allowed}, "may not spawn"},
      {%Yach.Error.Invalid.AgentLimit{reason: :isolation_unavailable},
       "workspace isolation is not available"},
      {:failed_start, ":failed_start"}
    ]

    for {error, message} <- errors do
      expect(Team, :spawn, fn _, _, _, _ -> {:error, error} end)

      assert {:error, text} =
               Agents.call(%{"action" => "spawn", "agent" => "missing", "task" => "work"}, %{
                 session_id: "root"
               })

      assert text =~ message
    end
  end

  test "rejects missing fields, invalid context and unknown actions" do
    for args <- [
          %{"action" => "spawn"},
          %{"action" => "spawn", "agent" => "e", "task" => " "},
          %{"action" => "spawn", "agent" => "e", "task" => "work", "context" => "bad"},
          %{"action" => "stop"},
          %{"action" => "dance"}
        ] do
      assert {:error, text} = Agents.call(args, %{})
      assert is_binary(text)
    end
  end

  test "rejects empty and foreign handles" do
    for args <- [
          %{"action" => "wait", "handles" => []},
          %{"action" => "wait"},
          %{"action" => "wait", "handles" => [12]}
        ] do
      assert {:error, text} = Agents.call(args, %{})
      assert is_binary(text)
    end

    expect(Team, :wait, fn "child", ["sibling-1"], _ -> {:error, "unknown agent sibling-1"} end)

    assert {:error, "unknown agent sibling-1"} =
             Agents.call(%{"action" => "wait", "handles" => ["sibling-1"]}, %{session_id: "child"})
  end

  test "wait renders terminal results and still-running handles using the jobs deadline" do
    now = System.monotonic_time(:millisecond)
    deadline = now + 5_000

    expect(Team, :wait, fn "root", ["e-1", "e-2", "e-3", "e-4", "e-5"], timeout ->
      upper = deadline - 2_000 - now
      lower = deadline - 2_000 - System.monotonic_time(:millisecond)
      assert lower <= timeout and timeout <= upper

      {:ok,
       [
         %{handle: "e-1", status: :done, text: "fixed", change: nil},
         %{handle: "e-2", status: :partial, text: "progress", change: nil},
         %{handle: "e-3", status: :failed, text: "error", change: nil},
         %{handle: "e-4", status: :cancelled, text: "stopped", change: nil},
         {:running, "e-5"}
       ]}
    end)

    assert {:ok,
            "[e-1 done]\nfixed\n\n[e-2 partial]\nprogress\n\n[e-3 failed]\nerror\n\n[e-4 cancelled]\nstopped\n\n[e-5 still running, call wait again or continue]"} =
             Agents.call(
               %{"action" => "wait", "handles" => ["e-1", "e-2", "e-3", "e-4", "e-5"]},
               %{session_id: "root", deadline_ms: deadline, server: self(), tool_call_id: "c1"}
             )
  end

  test "wait asks to call again when the team exits" do
    expect(Team, :wait, fn "root", ["e-1"], _ -> exit({:killed, {GenServer, :call, []}}) end)

    assert {:error, "wait interrupted, call wait again"} =
             Agents.call(%{"action" => "wait", "handles" => ["e-1"]}, %{session_id: "root"})
  end

  test "wait uses the jobs minimum and default timeout" do
    for {context, range} <- [
          {%{deadline_ms: System.monotonic_time(:millisecond)}, 1_000..1_000},
          {%{}, 118_000..118_000}
        ] do
      expect(Team, :wait, fn "root", ["e-1"], timeout ->
        assert timeout in range
        {:ok, [{:running, "e-1"}]}
      end)

      assert {:ok, _} =
               Agents.call(
                 %{"action" => "wait", "handles" => ["e-1"]},
                 Map.put(context, :session_id, "root")
               )
    end
  end

  test "lists descendants and stops only known descendants" do
    stub(Yach.Agents, :list, fn _cwd -> [] end)
    expect(Team, :roster, fn "root" -> [] end)

    assert {:ok, "no agents"} =
             Agents.call(%{"action" => "list"}, %{session_id: "root", cwd: System.tmp_dir!()})

    expect(Team, :roster, fn "root" ->
      [%{handle: "engineer-1", agent: "engineer", status: :asking, parent: :root}]
    end)

    assert {:ok, "root (operator session)\nengineer-1 (engineer) asking, parent root"} =
             Agents.call(%{"action" => "list"}, %{session_id: "root", cwd: System.tmp_dir!()})

    expect(Team, :stop, fn "root", "engineer-1" -> :ok end)

    assert {:ok, "stopped engineer-1"} =
             Agents.call(%{"action" => "stop", "handle" => "engineer-1"}, %{session_id: "root"})

    expect(Team, :stop, fn "root", "other-1" -> {:error, :unknown} end)

    assert {:error, "unknown agent other-1"} =
             Agents.call(%{"action" => "stop", "handle" => "other-1"}, %{session_id: "root"})
  end

  test "stamps spawns and finished waits on the session server" do
    context = %{session_id: "root", server: self(), tool_call_id: "c1"}
    expect(Team, :spawn, fn "root", "engineer", "fix", _ -> {:ok, "engineer-1"} end)

    assert {:ok, _} =
             Agents.call(%{"action" => "spawn", "agent" => "engineer", "task" => "fix"}, context)

    assert_received {:agent, :spawned, "engineer-1", "c1"}

    expect(Team, :wait, fn "root", ["e-1", "e-2"], _ ->
      {:ok, [%{handle: "e-1", status: :done, text: "fixed", change: nil}, {:running, "e-2"}]}
    end)

    assert {:ok, _} = Agents.call(%{"action" => "wait", "handles" => ["e-1", "e-2"]}, context)
    assert_received {:agent, :closed, "e-1", "c1"}
    refute_received {:agent, :closed, "e-2", _}
  end

  test "exposes the agents schema" do
    spec = Agents.spec()
    assert spec.name == "agents"
    assert spec.function == nil
    assert spec.parameters["required"] == ["action"]

    assert spec.parameters["properties"]["action"]["enum"] == [
             "spawn",
             "list",
             "wait",
             "stop",
             "send",
             "post",
             "log"
           ]

    assert spec.parameters["properties"]["context"]["enum"] == ["fresh", "fork"]
    assert spec.parameters["properties"]["handles"]["items"] == %{"type" => "string"}
  end
end

defmodule Yach.Tools.AgentsScopeTest do
  use Yach.DataCase

  alias Yach.Tools.Agents

  @moduletag :tmp_dir

  test "rejects non-descendants immediately through the real team", %{tmp_dir: cwd} do
    {:ok, root} = Yach.Sessions.start(model: "fake:m", cwd: cwd)
    on_exit(fn -> Yach.Sessions.stop(root) end)

    assert {:error, "unknown agent foreign-1"} =
             Agents.call(
               %{"action" => "wait", "handles" => ["foreign-1"]},
               %{session_id: root}
             )
  end
end
