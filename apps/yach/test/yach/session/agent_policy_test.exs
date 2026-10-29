defmodule Yach.Session.AgentPolicyTest do
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Sessions
  alias Yach.Store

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

    assert_receive {:tools, ["read"]}, 2_000
    assert_receive %Yach.Event{type: :tool_call_finished, data: %{result: {:error, e}}}, 2_000
    assert Exception.message(e) =~ "tool bash is not available to agent worker-1"
    assert_receive %Yach.Event{type: :turn_finished}, 2_000
    child_id = child.id
    refute_received {:decision, ^child_id}
    [result] = Enum.filter(Session.history(child.id), &(&1.message.role == :tool_result))
    assert result.message.metadata["policy"] == "denied"
  end

  test "server globs keep the mcp proxy and gate its calls; agents hides without subagents",
       ctx do
    owner = self()
    proxy = Yach.Tool.Entry.from_module(Yach.Tools.MCP)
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

    assert_receive {:tools, ["mcp"]}, 2_000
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
    assert_receive {:tools, names} when names != ["mcp"], 2_000
    assert "mcp" in names and "read" in names
    refute "agents" in names
    open_id = open.id
    assert_receive %Yach.Event{session_id: ^open_id, type: :turn_finished}, 2_000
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

      calls =
        if List.last(messages).role == :user,
          do:
            batches
            |> Enum.at(turn - 1, [])
            |> Enum.with_index(fn call, i ->
              if call.id == "", do: %{call | id: "c#{turn}-#{i}"}, else: call
            end),
          else: []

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
end
