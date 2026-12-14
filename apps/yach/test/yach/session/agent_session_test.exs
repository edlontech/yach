defmodule Yach.Session.AgentSessionTest do
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Sessions
  alias Yach.Store

  @moduletag :tmp_dir

  setup do
    Mimic.set_mimic_global()
    :ok
  end

  defp agent(fields \\ []) do
    struct!(
      %Yach.Agent{
        name: "engineer",
        description: "Builds things",
        body: "You are an engineer.",
        max_turns: 5,
        idle_timeout: 60_000,
        budget_warning: 0.5,
        tools: ["read", "bash"],
        allowed_subagents: ["scout"]
      },
      fields
    )
  end

  defp parent(cwd) do
    id = Ecto.UUID.generate()

    {:ok, parent} =
      Store.insert_session(%{
        id: id,
        root_session_id: "lineage-" <> id,
        team_id: "team-" <> id,
        model: "fake:parent",
        reasoning_effort: "low",
        permission_mode: "auto",
        cwd: cwd
      })

    parent
  end

  defp message(session_id, message, parent_id \\ nil) do
    {:ok, row} =
      Store.insert_message(%{session_id: session_id, message: message, parent_id: parent_id})

    row
  end

  defp start_agent(parent, context, agent \\ agent()) do
    {:ok, id} =
      Sessions.start_agent(%{
        parent: parent,
        agent: agent,
        handle: "engineer-1",
        context: context
      })

    on_exit(fn -> Sessions.stop(id) end)
    {:ok, child} = Store.fetch_session(id)
    child
  end

  defp start_root(cwd) do
    {:ok, id} = Sessions.start(model: "fake:m", cwd: cwd)
    on_exit(fn -> Sessions.stop(id) end)
    {:ok, root} = Store.fetch_session(id)
    root
  end

  defp write_agent(cwd, name) do
    dir = Path.join(cwd, ".yach/agents")
    File.mkdir_p!(dir)
    text = "---\nname: #{name}\ndescription: The #{name} agent\n---\nBody of #{name}.\n"
    File.write!(Path.join(dir, name <> ".md"), text)
  end

  defp system_prompt(id) do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      [%{role: :system, content: system} | _] = messages
      send(owner, {:system, system})
      assistant = Sycophant.Message.assistant("ok")

      {:ok,
       %Sycophant.Response{
         model: model,
         text: "ok",
         finish_reason: :stop,
         usage: %Sycophant.Usage{input_tokens: 1, output_tokens: 1},
         context: %Sycophant.Context{messages: messages ++ [assistant]}
       }}
    end)

    Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)
    assert :ok = Session.prompt(id, "hi")
    assert_receive {:system, system}
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}
    settle_session(id)
    system
  end

  test "starts a fresh agent session in the parent's team", %{tmp_dir: cwd} do
    parent = parent(cwd)
    message(parent.id, Sycophant.Message.user("parent work"))
    {:ok, parent} = Store.fetch_session(parent.id)
    child = start_agent(parent, :fresh)

    assert child.head_message_id == nil
    assert child.team_id == parent.team_id
    assert child.parent_session_id == parent.id
    assert child.root_session_id == parent.root_session_id
    assert child.agent == "engineer"
    assert child.handle == "engineer-1"
    assert child.system_prompt == "You are an engineer."
    assert child.model == "fake:parent"
    assert child.reasoning_effort == "low"
    assert child.permission_mode == nil
    assert child.cwd == cwd

    assert child.agent_config == %{
             "max_turns" => 5,
             "tools" => ["read", "bash"],
             "allowed_subagents" => ["scout"],
             "budget_warning" => 0.5,
             "idle_timeout" => 60_000,
             "isolation" => "none",
             "color" => nil
           }

    assert Session.history(child.id) == []
  end

  test "forks before an assistant message with open tool calls", %{tmp_dir: cwd} do
    parent = parent(cwd)
    user = message(parent.id, Sycophant.Message.user("spawn one"))
    call = %Sycophant.ToolCall{id: "c1", name: "agents", arguments: %{}}
    spawn = message(parent.id, %{Sycophant.Message.assistant("") | tool_calls: [call]}, user.id)
    {:ok, parent} = Store.fetch_session(parent.id)
    assert parent.head_message_id == spawn.id

    child = start_agent(parent, :fork)

    assert child.head_message_id == user.id
    assert Enum.map(Session.history(child.id), & &1.id) == [user.id]
  end

  test "forks before a partially answered tool batch", %{tmp_dir: cwd} do
    parent = parent(cwd)
    user = message(parent.id, Sycophant.Message.user("spawn and read"))
    read = %Sycophant.ToolCall{id: "c1", name: "read", arguments: %{}}
    spawn = %Sycophant.ToolCall{id: "c2", name: "agents", arguments: %{}}
    batch = %{Sycophant.Message.assistant("") | tool_calls: [read, spawn]}
    assistant = message(parent.id, batch, user.id)
    result = message(parent.id, Sycophant.Message.tool_result(read, "ok"), assistant.id)
    {:ok, parent} = Store.fetch_session(parent.id)
    assert parent.head_message_id == result.id

    child = start_agent(parent, :fork)

    assert child.head_message_id == user.id
    assert Enum.map(Session.history(child.id), & &1.id) == [user.id]
  end

  test "forks at a plain head message with the agent's own settings", %{tmp_dir: cwd} do
    parent = parent(cwd)
    user = message(parent.id, Sycophant.Message.user("question"))
    answer = message(parent.id, Sycophant.Message.assistant("answer"), user.id)
    {:ok, parent} = Store.fetch_session(parent.id)

    child = start_agent(parent, :fork, agent(model: "fake:agent", effort: :high, mode: :yolo))

    assert child.head_message_id == answer.id
    assert child.model == "fake:agent"
    assert child.reasoning_effort == "high"
    assert child.permission_mode == "yolo"
    assert Enum.map(Session.history(child.id), & &1.id) == [user.id, answer.id]
  end

  test "forks from an empty parent as fresh", %{tmp_dir: cwd} do
    parent = parent(cwd)
    assert parent.head_message_id == nil

    child = start_agent(parent, :fork)

    assert child.head_message_id == nil
    assert Session.history(child.id) == []
  end

  test "an agent's command opens its dialogs on the root's client", %{tmp_dir: cwd} do
    owner = self()
    name = "confirm_#{System.unique_integer([:positive])}"

    :ok =
      Yach.Command.Registry.register(%Yach.Command.Entry{
        name: name,
        description: "t",
        dispatch: {__MODULE__, :confirm_command, [owner]}
      })

    root = start_root(cwd)
    child = start_agent(root, :fresh)
    :ok = Session.subscribe(root.id)
    {:ok, client_id} = Session.attach_client(root.id)

    assert :ok = Session.command(child.id, name, "")

    root_id = root.id

    assert_receive %Yach.Event{
      session_id: ^root_id,
      type: :ui_request,
      data: %{request_id: ref, client_id: ^client_id, kind: :confirm, agent: "engineer-1"}
    }

    assert :ok = Session.ui_reply(root.id, ref, {:ok, true})
    assert_receive {:confirm_result, {:ok, true}}
  end

  def confirm_command(owner, _args, ctx) do
    send(owner, {:confirm_result, Yach.UI.confirm(ctx, "Proceed?", timeout: 1_000)})
    :ok
  end

  test "only operator sessions reload plugins on start", %{tmp_dir: cwd} do
    owner = self()

    Mimic.stub(Yach.Plugins, :reload, fn cwd ->
      send(owner, {:reload, cwd})
      :ok
    end)

    start_agent(parent(cwd), :fresh)
    refute_receive {:reload, _}, 200

    start_root(cwd)
    assert_receive {:reload, ^cwd}
  end

  describe "system prompt" do
    setup %{tmp_dir: cwd} do
      :ok = Yach.ProjectTrust.grant(cwd)
      write_agent(cwd, "scout")
      write_agent(cwd, "writer")
      :ok
    end

    test "an operator session lists every discovered agent", %{tmp_dir: cwd} do
      system = system_prompt(start_root(cwd).id)

      assert system =~ "<available_agents>"
      assert system =~ "<name>scout</name>"
      assert system =~ "<name>writer</name>"
      refute system =~ "spawned by"
    end

    test "an agent sees its body, identity and only its allowed agents", %{tmp_dir: cwd} do
      system = system_prompt(start_agent(start_root(cwd), :fresh).id)

      assert String.starts_with?(system, "You are an engineer.")
      assert system =~ "You are `engineer-1`, spawned by `root`."
      assert system =~ "<name>scout</name>"
      refute system =~ "<name>writer</name>"
    end

    test "each agent with memory access gets its own starting index", %{tmp_dir: cwd} do
      on_exit(fn -> File.rm_rf!(Yach.Memory.dir(cwd)) end)
      root = start_root(cwd)
      {:ok, _} = Yach.Memory.save(cwd, "style", "Short commits", "preference", "One line.")

      child = start_agent(root, :fresh, agent(tools: ["memory"]))
      {:ok, _} = Yach.Memory.save(cwd, "style", "Long commits", "preference", "More detail.")
      system = system_prompt(child.id)
      assert system =~ "Short commits"
      refute system =~ "Long commits"
      assert {:ok, current} = Yach.Memory.read(cwd, "style")
      assert current =~ "More detail."
    end

    test "deleting a memory leaves the resumed session's starting index intact", %{tmp_dir: cwd} do
      on_exit(fn -> File.rm_rf!(Yach.Memory.dir(cwd)) end)
      {:ok, _} = Yach.Memory.save(cwd, "style", "Short commits", "preference", "One line.")
      root = start_root(cwd)
      system = system_prompt(root.id)
      assert system =~ "Short commits"
      :ok = Sessions.stop(root.id)
      :ok = Yach.Memory.delete(cwd, "style")
      {:ok, _} = Sessions.resume(root.id)
      assert system_prompt(root.id) == system
      assert {:error, _} = Yach.Memory.read(cwd, "style")
    end

    test "an agent without the memory tool gets no project index", %{tmp_dir: cwd} do
      on_exit(fn -> File.rm_rf!(Yach.Memory.dir(cwd)) end)
      {:ok, _} = Yach.Memory.save(cwd, "style", "Short commits", "preference", "One line.")
      root = start_root(cwd)
      assert system_prompt(root.id) =~ "Short commits"
      child = start_agent(root, :fresh)
      refute system_prompt(child.id) =~ "Short commits"
    end

    test "an agent sees its MCP call limits after shared startup instructions", %{tmp_dir: cwd} do
      File.write!(Path.join(cwd, "AGENTS.md"), "Start with graph__index_status.")
      proxy = Yach.Tool.Entry.from_module(Yach.Tools.MCP)

      Mimic.stub(Yach.Plugins, :snapshot, fn cwd ->
        {:ok, snapshot} = Mimic.call_original(Yach.Plugins, :snapshot, [cwd])
        {:ok, %{snapshot | tools: snapshot.tools ++ [proxy]}}
      end)

      tools = ["read", "graph__search", "docs__*", "a2a__other"]
      child = start_agent(start_root(cwd), :fresh, agent(tools: tools))
      system = system_prompt(child.id)

      assert [instructions, limits] = String.split(system, "# MCP access")
      assert instructions =~ "Start with graph__index_status."
      assert limits =~ "graph__search"
      assert limits =~ "docs__*"
      refute limits =~ "a2a__other"
      refute limits =~ "graph__index_status"
      assert limits =~ "parent"
    end

    test "an agent without allowed subagents has no agent listing", %{tmp_dir: cwd} do
      child = start_agent(start_root(cwd), :fresh, agent(allowed_subagents: []))
      system = system_prompt(child.id)

      assert system =~ "You are `engineer-1`, spawned by `root`."
      refute system =~ "# Agents"
      refute system =~ "<available_agents>"
    end
  end
end
