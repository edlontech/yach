defmodule Yach.Session.AgentResumeTest do
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Session.Registry
  alias Yach.Sessions
  alias Yach.Team

  @moduletag :tmp_dir

  setup %{tmp_dir: cwd} do
    Mimic.set_mimic_global()
    File.mkdir_p!(Path.join(cwd, ".yach/agents"))
    File.write!(Path.join(cwd, ".yach/plugins.exs"), "%{plugins: []}")
    :ok = Yach.ProjectTrust.grant(cwd)

    File.write!(
      Path.join(cwd, ".yach/agents/engineer.md"),
      "---\nname: engineer\ndescription: Builds things\n---\nYou are an engineer.\n"
    )

    :ok
  end

  defp start_root(cwd) do
    {:ok, id} = Sessions.start(model: "fake:m", cwd: cwd)
    on_exit(fn -> Sessions.stop(id) end)
    Session.subscribe(id)
    id
  end

  defp response(model, messages, text, calls \\ []) do
    assistant = %Sycophant.Message{role: :assistant, content: text, tool_calls: calls}

    {:ok,
     %Sycophant.Response{
       model: model,
       text: text,
       tool_calls: calls,
       finish_reason: if(calls == [], do: :stop, else: :tool_use),
       usage: %Sycophant.Usage{input_tokens: 1, output_tokens: 1},
       context: %Sycophant.Context{messages: messages ++ [assistant]}
     }}
  end

  defp agents(id, arguments),
    do: %Sycophant.ToolCall{id: id, name: "agents", arguments: arguments}

  defp spawn_call(task),
    do: agents("spawn", %{"action" => "spawn", "agent" => "engineer", "task" => task})

  # An agent task "block <text>" waits for `:go` and answers <text>; other
  # agent tasks answer "report <task>". Root requests get
  # `reply.(last_message)` as tool calls.
  defp stub_model(reply) do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      stub_reply(reply, owner, model, messages)
    end)
  end

  defp stub_reply(reply, owner, model, messages) do
    case List.last(messages) do
      %{role: :user, content: "block " <> text} ->
        send(owner, {:blocked, self()})

        receive do
          :go -> response(model, messages, text)
        end

      %{role: :user, content: "task " <> text} ->
        response(model, messages, "report " <> text)

      last ->
        respond(reply.(last), model, messages)
    end
  end

  defp respond([], model, messages), do: response(model, messages, "ok")
  defp respond(calls, model, messages), do: response(model, messages, nil, calls)

  defp stop_team(root) do
    team = Registry.whereis({:team, root})
    ref = Process.monitor(team)
    :ok = Sessions.stop(root)
    assert_receive {:DOWN, ^ref, :process, _, _}, 2_000
  end

  defp restart(root) do
    stop_team(root)
    {:ok, ^root} = Sessions.resume(root)
  end

  defp interrupted(id) do
    Enum.filter(
      Session.history(id),
      &match?(%{"agent_result" => %{"status" => "interrupted"}}, &1.message.metadata)
    )
  end

  defp tool_result(id, call_id),
    do: Enum.find(Session.history(id), &(&1.message.tool_call_id == call_id))

  test "reports agents interrupted by a restart", %{tmp_dir: cwd} do
    stub_model(fn
      %{role: :user, content: "go"} -> [spawn_call("block forever")]
      _ -> []
    end)

    root = start_root(cwd)
    :ok = Session.prompt(root, "go")
    assert_receive {:blocked, _child}, 2_000
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^root}, 2_000
    assert tool_result(root, "spawn").message.metadata["agent"] == "engineer-1"

    restart(root)
    assert [notice] = interrupted(root)
    assert notice.message.content == "[engineer-1 interrupted: resume it from /agents]"
    assert notice.message.metadata["agent_result"]["handle"] == "engineer-1"

    :ok = Sessions.stop(root)
    {:ok, ^root} = Sessions.resume(root)
    assert [_one] = interrupted(root)
  end

  test "an agent still running when its root's server restarts is not reported", %{
    tmp_dir: cwd
  } do
    stub_model(fn
      %{role: :user, content: "go"} -> [spawn_call("block fixed it")]
      _ -> []
    end)

    root = start_root(cwd)
    :ok = Session.prompt(root, "go")
    assert_receive {:blocked, child}, 2_000
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^root}, 2_000

    Process.exit(Registry.whereis({:server, root}), :kill)
    assert_receive %Yach.Event{type: :session_started, session_id: ^root}, 2_000
    assert interrupted(root) == []

    send(child, :go)
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^root}, 2_000
  end

  test "an agent result held mid-turn survives its parent's crash", %{tmp_dir: cwd} do
    sleep = %Sycophant.ToolCall{id: "fg", name: "bash", arguments: %{"command" => "sleep 5"}}

    stub_model(fn
      %{role: :user, content: "go"} -> [spawn_call("block fixed it"), sleep]
      _ -> []
    end)

    {:ok, root} = Sessions.start(model: "fake:m", cwd: cwd, mode: :yolo)
    on_exit(fn -> Sessions.stop(root) end)
    Session.subscribe(root)
    :ok = Session.prompt(root, "go")
    assert_receive {:blocked, child}, 2_000
    send(child, :go)
    server = Registry.whereis({:server, root})
    wait_until(fn -> match?({:running_tools, %{notices: [_]}}, :sys.get_state(server)) end)

    Process.exit(server, :kill)
    assert_receive %Yach.Event{type: :session_started, session_id: ^root}, 2_000
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^root}, 2_000

    assert interrupted(root) == []

    assert Enum.any?(
             Session.history(root),
             &(&1.message.content == "[engineer-1 finished: done]\nfixed it")
           )
  end

  test "a child whose server restarts mid-task is reported failed at once", %{tmp_dir: cwd} do
    stub_model(fn
      %{role: :user, content: "go"} -> [spawn_call("block forever")]
      _ -> []
    end)

    root = start_root(cwd)
    :ok = Session.prompt(root, "go")
    assert_receive {:blocked, _request}, 2_000
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^root}, 2_000

    [child] = for row <- Yach.Store.list_team(root), row.handle == "engineer-1", do: row.id
    Process.exit(Registry.whereis({:server, child}), :kill)
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^root}, 2_000

    assert Enum.any?(
             Session.history(root),
             &(&1.message.content == "[engineer-1 finished: failed]\nsession restarted mid-task")
           )
  end

  test "a fork taken between a spawn and its result starts without notices", %{tmp_dir: cwd} do
    stub_model(fn
      %{role: :user, content: "go"} -> [spawn_call("block forever")]
      _ -> []
    end)

    root = start_root(cwd)
    :ok = Session.prompt(root, "go")
    assert_receive {:blocked, _child}, 2_000
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^root}, 2_000

    assert {:ok, fork} = Sessions.fork(root, tool_result(root, "spawn").id)
    on_exit(fn -> Sessions.stop(fork) end)
    assert Registry.whereis({:server, fork})
    assert interrupted(fork) == []
  end

  test "a forked agent gets no notices for its parent's other open spawns", %{tmp_dir: cwd} do
    stub_model(fn
      %{role: :user, content: "go"} -> [spawn_call("block forever")]
      _ -> []
    end)

    root = start_root(cwd)
    :ok = Session.prompt(root, "go")
    assert_receive {:blocked, _child}, 2_000
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^root}, 2_000
    [%{session_id: first}] = Team.roster(root)

    fork_spawn =
      agents("spawn2", %{
        "action" => "spawn",
        "agent" => "engineer",
        "task" => "task check",
        "context" => "fork"
      })

    stub_model(fn
      %{role: :user, content: "next"} ->
        :ok = Sessions.stop(first)
        [fork_spawn]

      _ ->
        []
    end)

    :ok = Session.prompt(root, "next")
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^root}, 2_000
    assert tool_result(root, "spawn2").message.metadata["agent"] == "engineer-2"
    second = Enum.find(Team.roster(root), &(&1.handle == "engineer-2")).session_id
    assert interrupted(second) == []
  end

  test "a spawn closed by a result notice is not reported", %{tmp_dir: cwd} do
    stub_model(fn
      %{role: :user, content: "go"} -> [spawn_call("task fix it")]
      _ -> []
    end)

    root = start_root(cwd)
    :ok = Session.prompt(root, "go")

    assert_receive %Yach.Event{
                     type: :message,
                     session_id: ^root,
                     data: %{message: %{message: %{metadata: %{"agent_result" => _}}}}
                   },
                   2_000

    assert_receive %Yach.Event{type: :turn_finished, session_id: ^root}, 2_000
    restart(root)
    assert interrupted(root) == []
  end

  test "a spawn closed by a wait result is not reported", %{tmp_dir: cwd} do
    stub_model(fn
      %{role: :user, content: "go"} -> [spawn_call("block fixed it")]
      %{role: :tool_result, content: "spawned " <> handle} -> [wait_call(handle)]
      _ -> []
    end)

    root = start_root(cwd)
    :ok = Session.prompt(root, "go")
    assert_receive {:blocked, child}, 2_000
    team = Registry.whereis({:team, root})
    wait_until(fn -> :sys.get_state(team).waiters != %{} end)
    send(child, :go)
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^root}, 2_000

    waited = tool_result(root, "wait")
    assert waited.message.content == "[engineer-1 done]\nfixed it"
    assert waited.message.metadata["agent_closed"] == ["engineer-1"]

    restart(root)
    assert interrupted(root) == []
  end

  test "a resumed agent rejoins the live team and stops with its root", %{tmp_dir: cwd} do
    stub_model(fn _ -> [] end)
    root = start_root(cwd)
    assert {:ok, "engineer-1"} = Team.spawn(root, "engineer", "task fix it")
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^root}, 2_000
    [%{session_id: child}] = Team.roster(root)

    sup = Registry.whereis({:supervisor, child})
    ref = Process.monitor(sup)
    :ok = Sessions.stop(child)
    assert_receive {:DOWN, ^ref, :process, _, _}
    assert [%{status: :stopped}] = Team.roster(root)

    {:ok, ^child} = Sessions.resume(child)
    assert [%{handle: "engineer-1", status: :idle}] = Team.roster(root)

    sup = Registry.whereis({:supervisor, child})
    ref = Process.monitor(sup)
    stop_team(root)
    assert_receive {:DOWN, ^ref, :process, _, _}
    assert Registry.whereis({:server, child}) == nil
  end

  defp wait_call(handle),
    do: agents("wait", %{"action" => "wait", "handles" => [handle]})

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
