defmodule Yach.Session.JobsFlowTest do
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Session.Jobs
  alias Yach.Sessions

  setup do
    Mimic.set_mimic_global()
    :ok
  end

  defp start_session(cwd, opts \\ []) do
    {:ok, id} = Sessions.start([model: "fake:m", cwd: cwd] ++ opts)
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
    wait_until(fn -> Enum.all?(Jobs.list(id), &(&1.status != :running)) end)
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
    assert_receive %Yach.Event{type: :turn_finished}, 2_000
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
  test "a user kill clears the segment and tells the model with its next turn", %{
    tmp_dir: cwd
  } do
    stub_model(fn
      %{role: :user, content: "go"} -> [bash("bg", "echo started; sleep 30")]
      _ -> []
    end)

    id = start_session(cwd)
    assert :ok = Session.prompt(id, "go")
    assert_receive %Yach.Event{type: :turn_started}
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}
    assert [%{id: "j1", status: :running}] = Session.jobs(id)

    assert Session.kill_job(id, "j1") == :ok
    assert [%{id: "j1", status: :killed}] = Session.jobs(id)
    assert Session.kill_job(id, "j1") == {:error, :finished}
    assert Session.kill_job(id, "j9") == {:error, :unknown}
    refute Map.has_key?(Session.segments(id), {"core", "jobs"})
    refute_receive %Yach.Event{type: :turn_started}, 300

    assert :ok = Session.prompt(id, "next")
    assert_receive {:request, %{role: :user, content: "next"}, messages}

    assert %{role: :user, content: "[job j1 finished: killed]" <> _} =
             Enum.find(messages, &match?(%{"job" => %{"id" => "j1"}}, &1.metadata))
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
        Enum.all?(Jobs.list(context.session_id), &(&1.status != :running))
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

  @tag :tmp_dir
  test "a job notice and a queued prompt held mid-turn survive a crash", %{tmp_dir: cwd} do
    stub_model(fn
      %{role: :user, content: "go"} -> [bash("bg", "echo done"), bash("fg", "sleep 5", false)]
      _ -> []
    end)

    id = start_session(cwd)
    assert :ok = Session.prompt(id, "go")
    server = Yach.Session.Registry.whereis({:server, id})
    wait_until(fn -> match?({:running_tools, %{notices: [_]}}, :sys.get_state(server)) end)
    assert {:queued, _} = Session.prompt(id, "later")

    Process.exit(server, :kill)
    assert_receive %Yach.Event{type: :session_started, data: %{recovered: true}}, 2_000
    wait_until(fn -> Enum.any?(Session.history(id), &(&1.message.content == "later")) end)

    contents = Enum.map(Session.history(id), & &1.message.content)
    assert Enum.any?(contents, &(is_binary(&1) and &1 =~ "[job j1 finished: "))
    refute Enum.any?(contents, &(is_binary(&1) and &1 =~ "[job j1 interrupted"))
    assert Session.queue(id) == []
  end

  @tag :tmp_dir
  test "runs a job-nested call while idle", %{tmp_dir: cwd} do
    File.write!(Path.join(cwd, "a.txt"), "contents\n")
    server = start_job(start_session(cwd))

    assert {:ok, text} = nested(server, "read", %{"path" => "a.txt"})
    assert text =~ "contents"
    assert {:idle, _} = :sys.get_state(server)
  end

  @tag :tmp_dir
  test "job-nested calls go through permissions", %{tmp_dir: cwd} do
    File.mkdir_p!(Path.join(cwd, ".yach"))
    File.write!(Path.join(cwd, ".yach/plugins.exs"), "%{plugins: []}")
    :ok = Yach.ProjectTrust.grant(cwd)
    id = start_session(cwd, mode: :ask)
    {:ok, _} = Session.attach_client(id)
    server = start_job(id)

    call = Task.async(fn -> nested(server, "bash", %{"command" => "echo nested"}) end)
    assert_receive %Yach.Event{type: :ui_request, data: request}, 2_000
    assert request.prompt =~ "echo nested"
    :ok = Session.ui_reply(id, request.request_id, {:ok, ["Allow once"]})
    assert {:ok, "nested" <> _} = Task.await(call)
  end

  @tag :tmp_dir
  test "a turn does not wait for job-nested calls", %{tmp_dir: cwd} do
    File.write!(Path.join(cwd, "a.txt"), "contents\n")
    read = %Sycophant.ToolCall{id: "r", name: "read", arguments: %{"path" => "a.txt"}}

    stub_model(fn
      %{role: :user, content: "go"} -> [read]
      _ -> []
    end)

    stub_blocking_bash()
    id = start_session(cwd)
    server = start_job(id)
    call = Task.async(fn -> nested(server, "bash", %{"command" => "block"}) end)
    assert_receive %Yach.Event{type: :tool_call_started, data: %{tool_call: %{id: "j1/1"}}}
    assert_receive {:blocked, blocked}

    assert :ok = Session.prompt(id, "go")
    assert_receive %Yach.Event{type: :tool_call_finished, data: %{tool_call: %{id: "r"}}}
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}
    assert Task.yield(call, 0) == nil
    send(blocked, :release)
    assert {:ok, "released"} = Task.await(call)
  end

  @tag :tmp_dir
  test "cancel leaves job-nested calls running", %{tmp_dir: cwd} do
    stub_blocking_bash()

    stub_model(fn
      %{role: :user, content: "go"} -> [bash("fg", "sleep 5", false)]
      _ -> []
    end)

    id = start_session(cwd)
    server = start_job(id)
    call = Task.async(fn -> nested(server, "bash", %{"command" => "block"}) end)
    assert_receive %Yach.Event{type: :tool_call_started, data: %{tool_call: %{id: "j1/1"}}}
    assert_receive {:blocked, blocked}
    assert :ok = Session.prompt(id, "go")
    assert_receive %Yach.Event{type: :tool_call_started, data: %{tool_call: %{id: "fg"}}}

    assert :ok = Session.cancel(id)
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :cancelled}}
    assert Task.yield(call, 0) == nil
    send(blocked, :release)
    assert {:ok, "released"} = Task.await(call)
  end

  @tag :tmp_dir
  test "refuses nested calls for a finished job", %{tmp_dir: cwd} do
    stub_model(fn _ -> [] end)
    server = start_job(start_session(cwd))
    send(server, {:job, :finished, finished_job()})

    assert {:error, "no running job j1"} = nested(server, "read", %{"path" => "a.txt"})
    assert {_state, %{pending: pending}} = :sys.get_state(server)
    assert pending == %{}
    assert_receive %Yach.Event{type: :turn_finished}
  end

  @tag :tmp_dir
  test "interrupts nested calls when the job ends", %{tmp_dir: cwd} do
    stub_blocking_bash()
    stub_model(fn _ -> [] end)
    server = start_job(start_session(cwd))
    call = Task.async(fn -> nested(server, "bash", %{"command" => "sleep 5"}) end)
    assert_receive %Yach.Event{type: :tool_call_started, data: %{tool_call: %{id: "j1/1"}}}

    send(server, {:job, :finished, finished_job()})
    message = Exception.message(%Yach.Error.Tool.Interrupted{name: "bash"})
    assert {:error, ^message} = Task.await(call)

    assert_receive {:request, %{content: "[job j1 finished" <> _} = notice, _}

    assert [%{"id" => "j1/1", "tool" => "bash", "status" => "interrupted"}] =
             notice.metadata["nested_calls"]

    assert_receive %Yach.Event{type: :turn_finished}
  end

  @tag :tmp_dir
  test "interrupts nested calls when the job is closed", %{tmp_dir: cwd} do
    stub_blocking_bash()
    server = start_job(start_session(cwd))
    call = Task.async(fn -> nested(server, "bash", %{"command" => "sleep 5"}) end)
    assert_receive %Yach.Event{type: :tool_call_started, data: %{tool_call: %{id: "j1/1"}}}

    send(server, {:job, :closed, "j1", "c1"})
    message = Exception.message(%Yach.Error.Tool.Interrupted{name: "bash"})
    assert {:error, ^message} = Task.await(call)
    assert {:idle, %{pending: pending, nested_audit: audit}} = :sys.get_state(server)
    assert pending == %{} and audit == %{}
  end

  @tag :tmp_dir
  test "a background script's nested bash asks for permission", %{tmp_dir: cwd} do
    enable_codemode()
    File.mkdir_p!(Path.join(cwd, ".yach"))
    File.write!(Path.join(cwd, ".yach/plugins.exs"), "%{plugins: []}")
    :ok = Yach.ProjectTrust.grant(cwd)

    stub_model(fn
      %{role: :user, content: "go"} ->
        [script("bg", ~S|Tools.call("bash", %{"command" => "echo nested"})|)]

      _ ->
        []
    end)

    id = start_session(cwd, mode: :ask)
    {:ok, _} = Session.attach_client(id)
    assert :ok = Session.prompt(id, "go")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 2_000
    assert_receive %Yach.Event{type: :ui_request, data: request}, 2_000
    assert request.prompt =~ "echo nested"
    assert :idle = Session.status(id)
    :ok = Session.ui_reply(id, request.request_id, {:ok, ["Allow once"]})

    assert_receive {:request, %{role: :user, content: "[job j1 finished" <> _} = notice, _},
                   2_000

    assert notice.content == ~s|[job j1 finished: exit 0]\n=> "nested\\n"|
    assert [%{"tool" => "bash", "status" => "ok"}] = notice.metadata["nested_calls"]
    assert notice.metadata["codemode"] == %{"nested_bytes" => 7, "output_bytes" => 13}
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}
  end

  @tag :tmp_dir
  test "a script can start and wait on a background bash job", %{tmp_dir: cwd} do
    enable_codemode()

    code = ~S"""
    Tools.call("bash", %{"command" => "sleep 0.2; echo x", "background" => true})
    Tools.call("jobs", %{"action" => "wait", "id" => "j2"})
    """

    stub_model(fn
      %{role: :user, content: "go"} -> [script("bg", code)]
      _ -> []
    end)

    id = start_session(cwd)
    assert :ok = Session.prompt(id, "go")

    assert_receive {:request, %{role: :user, content: "[job j1 finished: exit 0]\n" <> body}, _},
                   3_000

    assert body =~ "[job j2 finished: exit 0]\\nx\\n"
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}
    refute_receive {:request, %{role: :user, content: "[job j2" <> _}, _}, 300
  end

  defp script(id, code),
    do: %Sycophant.ToolCall{
      id: id,
      name: "codemode",
      arguments: %{"code" => code, "background" => true}
    }

  defp enable_codemode do
    :ok = Yach.Tools.set_codemode(true)
    on_exit(fn -> Yach.Tools.set_codemode(false) end)
  end

  defp nested(server, name, arguments),
    do: GenServer.call(server, {:nested_tool, "j1", name, arguments}, 10_000)

  defp finished_job,
    do: %{id: "j1", kind: :codemode, status: {:exit, 0}, output: "", truncated?: false}

  # `sleep 5` blocks in the BEAM instead of the shell, so killing the call
  # leaves no OS process behind; `block` waits until the test sends `:release`.
  defp stub_blocking_bash do
    owner = self()

    Mimic.stub(Yach.Tools.Bash, :call, fn
      %{"command" => "sleep 5"}, _context ->
        Process.sleep(5_000)
        {:ok, ""}

      %{"command" => "block"}, _context ->
        send(owner, {:blocked, self()})

        receive do
          :release -> {:ok, "released"}
        end

      arguments, context ->
        Mimic.call_original(Yach.Tools.Bash, :call, [arguments, context])
    end)
  end

  defp start_job(id) do
    server = Yach.Session.Registry.whereis({:server, id})
    send(server, {:job, :started, "j1", "c1"})
    server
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
