defmodule Yach.Session.JobsFlowTest do
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Sessions

  setup do
    Mimic.set_mimic_global()
    :ok
  end

  defp start_session(cwd) do
    {:ok, id} = Sessions.start(model: "fake:m", cwd: cwd)
    on_exit(fn -> Sessions.stop(id) end)
    Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)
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

  defp bash(id, command, background? \\ true) do
    arguments = %{"command" => command}
    arguments = if background?, do: Map.put(arguments, "background", true), else: arguments
    %Sycophant.ToolCall{id: id, name: "bash", arguments: arguments}
  end

  # `reply` maps the last message of a request to the tool calls to answer
  # with; anything else gets a plain text reply.
  defp stub_model(reply) do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      last = List.last(messages)
      send(owner, {:request, last, messages})

      case reply.(last) do
        [] -> response(model, messages, "ok")
        calls -> response(model, messages, nil, calls)
      end
    end)
  end

  defp notice?(row), do: match?(%{"job" => %{"id" => _}}, row.message.metadata)

  @tag :tmp_dir
  test "starts a runtime turn with the notice when idle", %{tmp_dir: cwd} do
    stub_model(fn
      %{role: :user, content: "go"} -> [bash("bg", "sleep 1; echo done")]
      _ -> []
    end)

    id = start_session(cwd)
    assert :ok = Session.prompt(id, "go")
    assert_receive %Yach.Event{type: :turn_started}
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}
    assert_receive %Yach.Event{type: :turn_started}, 3_000

    assert_receive {:request,
                    %{role: :user, content: "[job j1 finished: exit 0]\ndone" <> _} = notice, _}

    assert notice.metadata["job"] == %{"id" => "j1", "kind" => "bash", "status" => "exit 0"}
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}
  end

  @tag :tmp_dir
  test "delivers the notice with the next request of a running turn", %{tmp_dir: cwd} do
    stub_model(fn
      %{role: :user, content: "go"} -> [bash("bg", "sleep 0.3; echo late")]
      %{role: :tool_result, tool_call_id: "bg"} -> [bash("fg", "sleep 0.6", false)]
      _ -> []
    end)

    id = start_session(cwd)
    assert :ok = Session.prompt(id, "go")
    assert_receive %Yach.Event{type: :turn_started}

    assert_receive {:request, %{role: :user, content: "[job j1 finished: exit 0]\nlate" <> _},
                    messages},
                   2_000

    assert %{role: :tool_result, tool_call_id: "fg"} = Enum.at(messages, -2)
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}
    refute_receive %Yach.Event{type: :turn_started}, 300
  end

  @tag :tmp_dir
  test "a waited job produces no notice", %{tmp_dir: cwd} do
    wait = %Sycophant.ToolCall{
      id: "wait",
      name: "jobs",
      arguments: %{"action" => "wait", "id" => "j1"}
    }

    stub_model(fn
      %{role: :user, content: "go"} -> [bash("bg", "sleep 1; echo now")]
      %{role: :tool_result, tool_call_id: "bg"} -> [wait]
      _ -> []
    end)

    id = start_session(cwd)
    assert :ok = Session.prompt(id, "go")
    assert_receive %Yach.Event{type: :turn_started}
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 3_000
    refute_receive %Yach.Event{type: :turn_started}, 500

    history = Session.history(id)
    refute Enum.any?(history, &notice?/1)
    waited = Enum.find(history, &(&1.message.tool_call_id == "wait"))
    assert waited.message.content =~ "[job j1 finished: exit 0]"
    assert waited.message.metadata["job_closed"] == "j1"
    refute Map.has_key?(Session.segments(id), {"core", "jobs"})
  end

  @tag :tmp_dir
  test "batches notices that arrive while idle", %{tmp_dir: cwd} do
    stub_model(fn
      %{role: :user, content: "go"} ->
        [bash("a", "sleep 1; echo a"), bash("b", "sleep 1; echo b")]

      _ ->
        []
    end)

    id = start_session(cwd)
    assert :ok = Session.prompt(id, "go")
    assert_receive %Yach.Event{type: :turn_started}
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}

    server = Yach.Session.Registry.whereis({:server, id})
    :ok = :sys.suspend(server)
    wait_until(fn -> Enum.all?(Yach.Session.Jobs.list(id), &(&1.status != :running)) end)
    :ok = :sys.resume(server)

    assert_receive %Yach.Event{type: :turn_started}, 3_000
    assert_receive {:request, %{role: :user, content: "[job j" <> _}, messages}
    assert [first, second] = Enum.take(messages, -2)
    assert first.metadata["job"]["id"] in ["j1", "j2"]
    assert second.metadata["job"]["id"] in ["j1", "j2"]
    assert first.metadata["job"]["id"] != second.metadata["job"]["id"]
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}
    refute_receive %Yach.Event{type: :turn_started}, 300
  end

  @tag :tmp_dir
  test "holds a notice during compaction", %{tmp_dir: cwd} do
    owner = self()

    Mimic.stub(Yach.Session.Compaction, :due?, fn rows, _model ->
      match?(%{message: %{role: :tool_result}}, List.last(rows))
    end)

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      last = List.last(messages)

      cond do
        String.starts_with?(last.content || "", "Write a markdown summary") ->
          send(owner, {:summarizing, self()})

          receive do
            :go -> response(model, messages, "SUMMARY")
          after
            5_000 -> response(model, messages, "SUMMARY")
          end

        last.role == :user and last.content == "go" ->
          send(owner, {:request, last, messages})
          response(model, messages, nil, [bash("bg", "sleep 0.2; echo x")])

        true ->
          send(owner, {:request, last, messages})
          response(model, messages, "ok")
      end
    end)

    id = start_session(cwd)
    assert :ok = Session.prompt(id, "go")
    assert_receive {:summarizing, summarizer}
    assert_receive %Yach.Event{type: :ui_segment, data: %{key: "jobs", segment: nil}}, 2_000
    assert :compacting = Session.status(id)
    flush_requests()
    send(summarizer, :go)

    assert_receive %Yach.Event{type: :compaction_finished, data: %{outcome: :ok}}
    assert_receive {:request, last, _messages}
    assert %{role: :user, content: "[job j1 finished: exit 0]\nx" <> _} = last
  end

  @tag :tmp_dir
  test "stamps the start row and shows the segment", %{tmp_dir: cwd} do
    stub_model(fn
      %{role: :user, content: "go"} -> [bash("bg", "sleep 1; echo x")]
      _ -> []
    end)

    id = start_session(cwd)
    assert :ok = Session.prompt(id, "go")
    assert_receive %Yach.Event{type: :turn_started}
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}

    started = Enum.find(Session.history(id), &(&1.message.tool_call_id == "bg"))
    assert started.message.metadata["job"] == "j1"
    assert %{{"core", "jobs"} => %{text: "jobs 1"}} = Session.segments(id)

    assert_receive %Yach.Event{type: :turn_started}, 3_000
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}
    refute Map.has_key?(Session.segments(id), {"core", "jobs"})
  end

  @tag :tmp_dir
  test "stamps the start row of a job that finished before its call result", %{tmp_dir: cwd} do
    stub_model(fn
      %{role: :user, content: "go"} -> [bash("bg", "true")]
      _ -> []
    end)

    Mimic.stub(Yach.Tools.Bash, :call, fn arguments, context ->
      result = Mimic.call_original(Yach.Tools.Bash, :call, [arguments, context])

      wait_until(fn ->
        Enum.all?(Yach.Session.Jobs.list(context.session_id), &(&1.status != :running))
      end)

      result
    end)

    id = start_session(cwd)
    assert :ok = Session.prompt(id, "go")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 2_000

    started = Enum.find(Session.history(id), &(&1.message.tool_call_id == "bg"))
    assert started.message.metadata["job"] == "j1"
    assert Enum.any?(Session.history(id), &notice?/1)
  end

  @tag :tmp_dir
  test "marks running jobs interrupted on restart", %{tmp_dir: cwd} do
    stub_model(fn
      %{role: :user, content: "go"} -> [bash("bg", "sleep 30")]
      _ -> []
    end)

    id = start_session(cwd)
    assert :ok = Session.prompt(id, "go")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}

    jobs = Yach.Session.Registry.whereis({:jobs, id})
    %{jobs: %{"j1" => %{os_pid: sh}}} = :sys.get_state(jobs)
    wait_until(fn -> sleep_pid(Integer.to_string(sh)) end)
    sleep = sleep_pid(Integer.to_string(sh))

    Process.exit(Yach.Session.Registry.whereis({:server, id}), :kill)
    assert_receive %Yach.Event{type: :session_started, data: %{recovered: true}}, 2_000

    last = List.last(Session.history(id))
    assert %{role: :user, content: "[job j1 interrupted: " <> _} = last.message
    assert last.message.metadata["job"]["status"] == "interrupted"
    wait_until(fn -> not alive?(sleep) end)
  end

  defp sleep_pid(os_pid) do
    {children, _status} = System.cmd("pgrep", ["-P", os_pid])

    Enum.find_value(String.split(children), fn pid ->
      {name, _status} = System.cmd("ps", ["-o", "comm=", "-p", pid])
      if Path.basename(String.trim(name)) == "sleep", do: pid, else: sleep_pid(pid)
    end)
  end

  defp alive?(os_pid),
    do: match?({_, 0}, System.cmd("kill", ["-0", os_pid], stderr_to_stdout: true))

  defp flush_requests do
    receive do
      {:request, _, _} -> flush_requests()
    after
      0 -> :ok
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
