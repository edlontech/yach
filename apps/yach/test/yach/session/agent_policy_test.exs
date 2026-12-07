defmodule Yach.Session.AgentPolicyTest do
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Sessions
  alias Yach.Store
  alias Yach.Tool.Entry

  @moduletag :tmp_dir

  @question %{
    "question" => "Which database?",
    "header" => "DB",
    "options" => [
      %{"label" => "Postgres", "description" => "Managed"},
      %{"label" => "SQLite", "description" => "Zero ops"}
    ]
  }

  setup %{tmp_dir: cwd} do
    Mimic.set_mimic_global()
    Mimic.stub(Yach.Team, :acquire_slot, fn _session_id -> :ok end)
    File.mkdir_p!(Path.join(cwd, ".yach"))
    File.write!(Path.join(cwd, ".yach/plugins.exs"), "%{plugins: []}")
    :ok = Yach.ProjectTrust.grant(cwd)
    Mimic.stub(Yach.Tools.Bash, :call, fn %{"command" => command}, _ -> {:ok, command} end)
    %{cwd: cwd}
  end

  test "clamps a yolo agent under an ask root", ctx do
    owner = self()

    Mimic.stub(Yach.Tools.Read, :call, fn _, context ->
      send(owner, {:read, context})
      {:ok, "x"}
    end)

    script([[bash("echo hi")], [read()]])
    root = start_root(ctx, :ask)
    child = start_child(root, "worker-1", mode: :yolo)
    :ok = Session.subscribe(child.id)
    :ok = Session.prompt(child.id, "run")

    root_id = root.id
    assert_receive %Yach.Event{session_id: ^root_id, type: :ui_request, data: request}, 2_000
    assert %{agent: "worker-1"} = request
    assert request.prompt =~ "echo hi"
    :ok = Session.ui_reply(root.id, request.request_id, {:ok, ["Allow once"]})
    assert_receive %Yach.Event{type: :turn_finished}, 2_000

    :ok = Session.set_mode(root.id, :auto)
    :ok = Session.prompt(child.id, "read")
    assert_receive {:read, %{mode: :auto} = context}, 2_000
    assert %{handle: "worker-1", agent: "worker", parent_agent: "root", isolated: false} = context
    assert context.ui_server == Yach.Session.Registry.whereis({:server, root.id})
    child_id = child.id
    assert_receive %Yach.Event{session_id: ^child_id, type: :turn_finished}, 2_000
  end

  test "an ask agent under a yolo root still asks and an unset mode inherits", ctx do
    owner = self()

    Mimic.stub(Yach.Tools.Read, :call, fn _, context ->
      send(owner, {:read, context})
      {:ok, "x"}
    end)

    script([[bash("echo hi")]])
    root = start_root(ctx, :yolo)
    child = start_child(root, "worker-1", mode: :ask)
    :ok = Session.subscribe(child.id)
    :ok = Session.prompt(child.id, "run")

    root_id = root.id
    assert_receive %Yach.Event{session_id: ^root_id, type: :ui_request, data: request}, 2_000
    assert %{agent: "worker-1"} = request
    :ok = Session.ui_reply(root.id, request.request_id, {:ok, ["Deny"]})
    assert_receive %Yach.Event{type: :turn_finished}, 2_000

    script([[read()]])
    {:ok, child} = Store.fetch_session(child.id)
    grandchild = start_child(child, "worker-2", mode: nil)
    other = start_child(root, "worker-3", mode: nil)
    :ok = Session.subscribe(grandchild.id)
    :ok = Session.subscribe(other.id)
    :ok = Session.prompt(grandchild.id, "read")
    assert_receive {:read, %{handle: "worker-2", mode: :ask, parent_agent: "worker"}}, 2_000
    :ok = Session.prompt(other.id, "read")
    assert_receive {:read, %{handle: "worker-3", mode: :yolo}}, 2_000
    {grandchild_id, other_id} = {grandchild.id, other.id}
    assert_receive %Yach.Event{session_id: ^grandchild_id, type: :turn_finished}, 2_000
    assert_receive %Yach.Event{session_id: ^other_id, type: :turn_finished}, 2_000
  end

  test "routes a child ask to the root client", ctx do
    script([[ask()], [ask()]])
    root = start_root(ctx, :ask)
    child = start_child(root, "worker-1")
    :ok = Session.subscribe(child.id)
    :ok = Session.prompt(child.id, "ask")

    root_id = root.id
    assert_receive %Yach.Event{session_id: ^root_id, type: :ui_request, data: request}, 2_000
    assert %{agent: "worker-1", prompt: "DB: Which database?"} = request
    :ok = Session.ui_reply(root.id, request.request_id, {:ok, ["Postgres"]})

    assert_receive %Yach.Event{
                     type: :tool_call_finished,
                     data: %{result: {:ok, "Q: Which database?\nA: Postgres"}}
                   },
                   2_000

    assert_receive %Yach.Event{type: :turn_finished}, 2_000

    :ok = Sessions.stop(root.id)
    {:ok, _} = Session.attach_client(child.id)
    :ok = Session.prompt(child.id, "ask again")

    child_id = child.id
    assert_receive %Yach.Event{session_id: ^child_id, type: :ui_request, data: request}, 2_000
    assert %{agent: "worker-1"} = request
    :ok = Session.ui_reply(child.id, request.request_id, {:ok, ["SQLite"]})

    assert_receive %Yach.Event{
                     type: :tool_call_finished,
                     data: %{result: {:ok, "Q: Which database?\nA: SQLite"}}
                   },
                   2_000
  end

  test "hides and rejects tools outside the allowlist without asking permissions", ctx do
    owner = self()
    handler = "agent-policy-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler,
        [:yach, :permissions, :decide, :start],
        fn _, _, metadata, _ -> send(owner, {:decision, metadata.session_id}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    script([[bash("echo hi")]])
    root = start_root(ctx, :ask)
    child = start_child(root, "worker-1", tools: ["read"])
    :ok = Session.subscribe(child.id)
    :ok = Session.prompt(child.id, "run")

    assert_receive {:tools, names}, 2_000
    assert Enum.sort(names) == ["agents", "read"]
    assert_receive %Yach.Event{type: :tool_call_finished, data: %{result: {:error, e}}}, 2_000
    assert Exception.message(e) =~ "tool bash is not available to agent worker-1"
    assert_receive %Yach.Event{type: :turn_finished}, 2_000
    child_id = child.id
    refute_received {:decision, ^child_id}
    [result] = Enum.filter(Session.history(child.id), &(&1.message.role == :tool_result))
    assert result.message.metadata["policy"] == "denied"
  end

  test "server globs keep the mcp proxy and gate its calls; agents stays visible without subagents",
       ctx do
    owner = self()
    proxy = Entry.from_module(Yach.Tools.MCP)
    agents = %{proxy | spec: %{proxy.spec | name: "agents"}}

    Mimic.stub(Yach.Plugins, :snapshot, fn cwd ->
      {:ok, snapshot} = Mimic.call_original(Yach.Plugins, :snapshot, [cwd])
      {:ok, %{snapshot | tools: snapshot.tools ++ [proxy, agents]}}
    end)

    Mimic.stub(Yach.MCP.Catalog, :entry, fn _scopes, name ->
      {:ok,
       %{proxy | spec: %{proxy.spec | name: name}, dispatch: {__MODULE__, :mcp_tool, [owner]}}}
    end)

    script([[mcp("a", "codebase-memory-mcp__search_graph"), mcp("b", "other__tool")]])
    root = start_root(ctx, :yolo)
    child = start_child(root, "worker-1", tools: ["codebase-memory-mcp__*"])
    :ok = Session.subscribe(child.id)
    :ok = Session.prompt(child.id, "search")

    assert_receive {:tools, names}, 2_000
    assert names |> Enum.uniq() |> Enum.sort() == ["agents", "mcp"]
    assert_receive {:mcp_called, %{"query" => "x"}}, 2_000

    results =
      for _ <- 1..2 do
        assert_receive %Yach.Event{type: :tool_call_finished, data: data}, 2_000
        {data.tool_call.id, data.result}
      end
      |> Map.new()

    assert {:ok, "found"} = results["a"]
    assert {:error, e} = results["b"]
    assert Exception.message(e) =~ "tool other__tool is not available to agent worker-1"
    assert_receive %Yach.Event{type: :turn_finished}, 2_000

    script([[]])
    open = start_child(root, "worker-2", tools: ["*"], allowed_subagents: [])
    :ok = Session.subscribe(open.id)
    :ok = Session.prompt(open.id, "list")
    assert_receive {:tools, names} when names != ["agents", "mcp", "agents"], 2_000
    assert "mcp" in names and "read" in names
    assert "agents" in names
    open_id = open.id
    assert_receive %Yach.Event{session_id: ^open_id, type: :turn_finished}, 2_000
  end

  test "lists the whole team to any member", ctx do
    root = messaging_team(ctx)
    [first, second] = Yach.Team.roster(root.id)

    expected =
      "root (operator session)\nengineer-1 (engineer) idle, parent root: Builds things\nengineer-2 (engineer) idle, parent root: Builds things"

    for caller <- [root.id, first.session_id, second.session_id] do
      assert {:ok, ^expected} =
               Yach.Tools.Agents.call(%{"action" => "list"}, %{session_id: caller, cwd: ctx.cwd})
    end

    assert {:error, "unknown agent engineer-1"} =
             Yach.Tools.Agents.call(%{"action" => "wait", "handles" => ["engineer-1"]}, %{
               session_id: second.session_id
             })

    assert {:error, "unknown agent engineer-1"} =
             Yach.Tools.Agents.call(%{"action" => "stop", "handle" => "engineer-1"}, %{
               session_id: second.session_id
             })

    File.rm!(Path.join(ctx.cwd, ".yach/agents/engineer.md"))
    Mimic.stub(Yach.Agents, :list, fn _cwd -> [] end)

    assert {:ok, text} =
             Yach.Tools.Agents.call(%{"action" => "list"}, %{
               session_id: second.session_id,
               cwd: ctx.cwd
             })

    assert text ==
             "root (operator session)\nengineer-1 (engineer) idle, parent root\nengineer-2 (engineer) idle, parent root"
  end

  test "an agent messages its sibling through the tool", ctx do
    root = messaging_team(ctx)
    [first, second] = Yach.Team.roster(root.id)
    assert Session.status(second.session_id) == :idle
    :ok = Session.subscribe(first.session_id)
    :ok = Session.prompt(first.session_id, "message sibling")

    assert_receive %Yach.Event{
                     type: :tool_call_finished,
                     data: %{result: {:ok, "sent to engineer-2"}}
                   },
                   2_000

    assert_receive {:sibling_request, messages}, 2_000
    assert Enum.any?(messages, &(&1.content == "[message from engineer-1]\nhello sibling"))
    second_id = second.session_id
    :ok = Session.subscribe(second_id)

    if Session.status(second_id) != :idle do
      assert_receive %Yach.Event{session_id: ^second_id, type: :turn_finished}, 2_000
    end

    first_id = first.session_id
    assert_receive %Yach.Event{session_id: ^first_id, type: :turn_finished}, 2_000
  end

  test "agents is available to every agent", ctx do
    root = messaging_team(ctx)
    [first, _second] = Yach.Team.roster(root.id)
    :ok = Session.subscribe(first.session_id)
    :ok = Session.prompt(first.session_id, "try spawn")
    assert_receive {:messaging_tools, names}, 2_000
    assert Enum.sort(names) == ["agents", "read"]
    assert_receive %Yach.Event{type: :tool_call_finished, data: %{result: {:error, text}}}, 2_000
    assert %Yach.Error.Tool.Failed{reason: reason} = text
    assert reason == Exception.message(%Yach.Error.Invalid.AgentLimit{reason: :not_allowed})
    first_id = first.session_id
    assert_receive %Yach.Event{session_id: ^first_id, type: :turn_finished}, 2_000
  end

  defp messaging_team(ctx) do
    owner = self()
    File.mkdir_p!(Path.join(ctx.cwd, ".yach/agents"))

    File.write!(
      Path.join(ctx.cwd, ".yach/agents/engineer.md"),
      "---\nname: engineer\ndescription: Builds things\ntools: read\n---\nBuild things.\n"
    )

    Mimic.stub(Sycophant, :generate_text, fn model, messages, opts ->
      calls =
        case List.last(messages) do
          %{role: :user, content: "message sibling"} ->
            [
              %Sycophant.ToolCall{
                id: "send",
                name: "agents",
                arguments: %{"action" => "send", "to" => "engineer-2", "text" => "hello sibling"}
              }
            ]

          %{role: :user, content: "try spawn"} ->
            send(owner, {:messaging_tools, Enum.map(opts[:tools], & &1.name)})

            [
              %Sycophant.ToolCall{
                id: "spawn",
                name: "agents",
                arguments: %{"action" => "spawn", "agent" => "engineer", "task" => "work"}
              }
            ]

          %{role: :user, content: "[message from engineer-1]" <> _} ->
            send(owner, {:sibling_request, messages})
            []

          _ ->
            []
        end

      assistant = %Sycophant.Message{role: :assistant, content: "done", tool_calls: calls}

      {:ok,
       %Sycophant.Response{
         model: model,
         text: "done",
         tool_calls: calls,
         context: %Sycophant.Context{messages: messages ++ [assistant]}
       }}
    end)

    root = start_root(ctx, :yolo)

    for _ <- 1..2 do
      assert {:ok, _handle} = Yach.Team.spawn(root.id, "engineer", "work")
    end

    for handle <- ["engineer-1", "engineer-2"] do
      assert {:ok, [_result]} = Yach.Team.wait(root.id, [handle], 2_000)
    end

    root
  end

  def mcp_tool(owner, arguments, _context) do
    send(owner, {:mcp_called, arguments})
    {:ok, "found"}
  end

  defp bash(command),
    do: %Sycophant.ToolCall{id: "", name: "bash", arguments: %{"command" => command}}

  defp read, do: %Sycophant.ToolCall{id: "", name: "read", arguments: %{"path" => "x"}}

  defp ask,
    do: %Sycophant.ToolCall{
      id: "",
      name: "ask_user_question",
      arguments: %{"questions" => [@question]}
    }

  defp mcp(id, name) do
    %Sycophant.ToolCall{
      id: id,
      name: "mcp",
      arguments: %{"call" => name, "args" => %{"query" => "x"}}
    }
  end

  defp script(batches) do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, opts ->
      send(owner, {:tools, Enum.map(opts[:tools], & &1.name)})
      turn = Enum.count(messages, &(&1.role == :user))

      calls = if List.last(messages).role == :user, do: batch_calls(batches, turn), else: []

      assistant = %Sycophant.Message{role: :assistant, content: "done", tool_calls: calls}

      {:ok,
       %Sycophant.Response{
         model: model,
         text: "done",
         tool_calls: calls,
         context: %Sycophant.Context{messages: messages ++ [assistant]}
       }}
    end)
  end

  defp batch_calls(batches, turn) do
    batches
    |> Enum.at(turn - 1, [])
    |> Enum.with_index(fn call, i -> name_call(call, turn, i) end)
  end

  defp name_call(%{id: ""} = call, turn, i), do: %{call | id: "c#{turn}-#{i}"}
  defp name_call(call, _turn, _i), do: call

  defp start_root(ctx, mode) do
    {:ok, id} = Sessions.start(model: "fake:m", cwd: ctx.cwd, mode: mode)
    on_exit(fn -> Sessions.stop(id) end)
    :ok = Session.subscribe(id)
    {:ok, _} = Session.attach_client(id)
    {:ok, root} = Store.fetch_session(id)
    root
  end

  defp start_child(parent, handle, fields \\ []) do
    agent =
      struct!(
        %Yach.Agent{name: "worker", description: "Works", body: "You work.", tools: ["*"]},
        fields
      )

    {:ok, id} =
      Sessions.start_agent(%{parent: parent, agent: agent, handle: handle, context: :fresh})

    on_exit(fn -> Sessions.stop(id) end)
    {:ok, child} = Store.fetch_session(id)
    child
  end

  test "an a2a__<agent> pattern allows reading every agent but sending only to that one",
       ctx do
    a2a = Entry.from_module(Yach.Tools.A2A)
    a2a = %{a2a | dispatch: {__MODULE__, :a2a_tool, []}}

    Mimic.stub(Yach.Plugins, :snapshot, fn cwd ->
      {:ok, snapshot} = Mimic.call_original(Yach.Plugins, :snapshot, [cwd])
      {:ok, %{snapshot | tools: snapshot.tools ++ [a2a]}}
    end)

    call = &%Sycophant.ToolCall{id: &1, name: "a2a", arguments: &2}

    script([
      [
        call.("l", %{"action" => "list"}),
        call.("s", %{"action" => "send", "agent" => "research", "message" => "x"}),
        call.("o", %{"action" => "send", "agent" => "other", "message" => "x"})
      ]
    ])

    root = start_root(ctx, :yolo)
    child = start_child(root, "worker-1", tools: ["a2a__research"])
    :ok = Session.subscribe(child.id)
    :ok = Session.prompt(child.id, "go")

    assert_receive {:tools, names}, 2_000
    assert "a2a" in names

    results =
      for _ <- 1..3 do
        assert_receive %Yach.Event{type: :tool_call_finished, data: data}, 2_000
        {data.tool_call.id, data.result}
      end
      |> Map.new()

    assert {:ok, "list"} = results["l"]
    assert {:ok, "send"} = results["s"]
    assert {:error, e} = results["o"]
    assert Exception.message(e) =~ "tool a2a__other is not available to agent worker-1"
  end

  def a2a_tool(arguments, _context), do: {:ok, arguments["action"]}
end
