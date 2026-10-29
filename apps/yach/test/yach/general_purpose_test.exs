defmodule Yach.GeneralPurposeTest do
  use Yach.DataCase

  alias Yach.Agents
  alias Yach.Session
  alias Yach.Sessions
  alias Yach.Store
  alias Yach.Team

  @moduletag :tmp_dir

  setup do
    Mimic.set_mimic_global()
    :ok
  end

  test "General Purpose is available without agent files or project trust", %{tmp_dir: cwd} do
    opts = [home: Path.join(cwd, "home"), trusted?: false, plugin_dirs: []]

    assert [%{name: "general-purpose", display_name: "General Purpose", scope: :builtin}] =
             Agents.list(cwd, opts)

    assert {:ok, agent} = Agents.fetch(cwd, "general-purpose", opts)
    assert File.regular?(agent.path)
    assert agent.model == nil
    assert agent.effort == nil
    assert agent.mode == nil
    assert agent.tools == ["*"]
  end

  test "a trusted definition can override the built-in", %{tmp_dir: cwd} do
    dir = Path.join(cwd, ".yach/agents")
    File.mkdir_p!(dir)

    File.write!(Path.join(dir, "custom.md"), """
    ---
    name: general-purpose
    description: Custom worker
    model: fake:custom
    ---
    Custom instructions.
    """)

    opts = [home: Path.join(cwd, "home"), plugin_dirs: []]

    assert {:ok, %{scope: :project_yach, model: "fake:custom"}} =
             Agents.fetch(cwd, "general-purpose", opts ++ [trusted?: true])

    assert {:ok, %{scope: :builtin, model: nil}} =
             Agents.fetch(cwd, "general-purpose", opts ++ [trusted?: false])
  end

  test "spawns through the tool with the main model, effort and live permission mode", %{
    tmp_dir: cwd
  } do
    owner = self()

    Mimic.stub(Yach.Tools.Bash, :call, fn _, context ->
      send(owner, {:bash, context})
      {:ok, "done"}
    end)

    stub_model(owner, "bash", %{"command" => "echo hello"})
    root = start_root(cwd)
    :ok = Session.subscribe(root.id)
    {:ok, _} = Session.attach_client(root.id)

    assert {:ok, "spawned general-purpose-1"} =
             Yach.Tools.Agents.call(
               %{"action" => "spawn", "agent" => "general-purpose", "task" => "work"},
               %{session_id: root.id, server: self(), tool_call_id: "spawn"}
             )

    assert_receive {:agent, :spawned, "general-purpose-1", "spawn"}
    child = child(root.id, "general-purpose-1")
    assert child.model == "fake:main"
    assert child.reasoning_effort == "high"
    assert child.permission_mode == nil
    assert child.agent_config["tools"] == ["*"]
    assert "general-purpose" in child.agent_config["allowed_subagents"]

    assert_receive {:request, "fake:main", system, opts}, 2_000
    assert system =~ "<name>general-purpose</name>"
    assert opts[:reasoning_effort] == :high

    root_id = root.id
    assert_receive %Yach.Event{session_id: ^root_id, type: :ui_request, data: request}, 2_000
    assert request.agent == "general-purpose-1"
    refute_received {:bash, _}
    :ok = Session.ui_reply(root.id, request.request_id, {:ok, ["Allow once"]})
    assert_receive {:bash, %{mode: :ask}}, 2_000
    assert {:ok, [%{status: :done}]} = Team.wait(root.id, ["general-purpose-1"], 2_000)

    :ok = Session.set_mode(root.id, :yolo)
    :ok = Session.subscribe(child.id)
    :ok = Session.prompt(child.id, "work")
    assert_receive {:bash, %{mode: :yolo}}, 2_000
    child_id = child.id
    assert_receive %Yach.Event{session_id: ^child_id, type: :turn_finished}, 2_000
  end

  test "nested General Purpose uses the main settings without widening its caller's permissions",
       %{tmp_dir: cwd} do
    owner = self()

    Mimic.stub(Yach.Tools.Read, :call, fn _, context ->
      send(owner, {:read, context})
      {:ok, "done"}
    end)

    stub_model(owner, "read", %{"path" => "file"})
    root = start_root(cwd)

    restricted = %Yach.Agent{
      name: "specialist",
      body: "Specialist instructions.",
      model: "fake:specialist",
      effort: :low,
      mode: :yolo,
      tools: ["read"],
      allowed_subagents: ["general-purpose"]
    }

    {:ok, parent_id} =
      Sessions.start_agent(%{
        parent: root,
        agent: restricted,
        handle: "specialist-1",
        context: :fresh
      })

    :ok = Session.set_model(root.id, "fake:updated")
    :ok = Session.set_effort(root.id, :medium)
    assert {:ok, "general-purpose-1"} = Team.spawn(parent_id, "general-purpose", "work")
    child = child(root.id, "general-purpose-1")

    assert child.model == "fake:updated"
    assert child.reasoning_effort == "medium"
    assert child.agent_config["tools"] == ["read"]
    assert child.agent_config["allowed_subagents"] == ["general-purpose"]

    assert_receive {:request, "fake:updated", _system, opts}, 2_000
    assert opts[:reasoning_effort] == :medium
    assert Enum.sort(Enum.map(opts[:tools], & &1.name)) == ["agents", "read"]
    assert_receive {:read, %{mode: :ask}}, 2_000
    assert {:ok, [%{status: :done}]} = Team.wait(parent_id, ["general-purpose-1"], 2_000)
  end

  defp start_root(cwd) do
    File.mkdir_p!(Path.join(cwd, ".yach"))
    File.write!(Path.join(cwd, ".yach/plugins.exs"), "%{plugins: []}")
    :ok = Yach.ProjectTrust.grant(cwd)
    {:ok, id} = Sessions.start(model: "fake:main", effort: :high, mode: :ask, cwd: cwd)
    on_exit(fn -> Sessions.stop(id) end)
    {:ok, root} = Store.fetch_session(id)
    root
  end

  defp child(root_id, handle) do
    member = Enum.find(Team.roster(root_id), &(&1.handle == handle))
    {:ok, child} = Store.fetch_session(member.session_id)
    child
  end

  defp stub_model(owner, tool, arguments) do
    Mimic.stub(Sycophant, :generate_text, fn model, messages, opts ->
      calls =
        if List.last(messages).content == "work" do
          send(owner, {:request, model, hd(messages).content, opts})
          [%Sycophant.ToolCall{id: Ecto.UUID.generate(), name: tool, arguments: arguments}]
        else
          []
        end

      assistant = %{Sycophant.Message.assistant("done") | tool_calls: calls}

      {:ok,
       %Sycophant.Response{
         model: model,
         text: "done",
         tool_calls: calls,
         context: %Sycophant.Context{messages: messages ++ [assistant]}
       }}
    end)
  end
end
