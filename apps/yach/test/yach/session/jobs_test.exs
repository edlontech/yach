defmodule Yach.Session.JobsTest do
  use ExUnit.Case, async: true

  alias Yach.Session.Jobs

  @moduletag :tmp_dir

  setup %{tmp_dir: cwd} = tags do
    session_id = "jobs-#{System.unique_integer([:positive])}"
    opts = [session: %{id: session_id}] ++ Map.get(tags, :jobs_opts, [])
    start_supervised!({Task.Supervisor, name: Yach.Session.Registry.via({:tasks, session_id})})
    jobs = start_supervised!({Jobs, opts})
    context = %{session_id: session_id, cwd: cwd, server: self(), tool_call_id: "c1"}
    %{id: session_id, jobs: jobs, context: context}
  end

  test "streams output and reports the exit code", %{context: context} do
    assert {:ok, "j1"} = Jobs.start_shell(context, "printf 'a\\nb\\n'; exit 3")

    assert {:job, :started, "j1", "c1"} = next_job_message()

    assert {:job, :finished, %{id: "j1", status: {:exit, 3}, output: "a\nb\n"}} =
             next_job_message()
  end

  test "wait returns the final job and suppresses the notice", %{id: id, context: context} do
    {:ok, job_id} = Jobs.start_shell(context, "sleep 0.2; echo done")

    assert {:ok, %{status: {:exit, 0}, output: "done\n"}} = Jobs.wait(id, job_id, 5_000)
    refute_receive {:job, :finished, _}
  end

  test "wait times out with the job still running", %{id: id, context: context} do
    {:ok, job_id} = Jobs.start_shell(context, "sleep 2")

    assert {:ok, %{status: :running}} = Jobs.wait(id, job_id, 100)
    assert {:error, :unknown} = Jobs.wait(id, "j9", 100)
    :ok = Jobs.kill(id, job_id)
  end

  test "a waiter that died does not suppress the notice", %{id: id, context: context} do
    {:ok, job_id} = Jobs.start_shell(context, "sleep 0.3")
    waiter = spawn(fn -> Jobs.wait(id, job_id, 5_000) end)
    Process.sleep(50)
    Process.exit(waiter, :kill)

    assert_receive {:job, :finished, %{id: ^job_id, status: {:exit, 0}}}
  end

  test "kill ends the process", %{id: id, jobs: jobs, context: context} do
    {:ok, job_id} = Jobs.start_shell(context, "sleep 30")
    pids = process_tree(jobs, job_id)

    assert :ok = Jobs.kill(id, job_id)
    assert {:ok, %{status: :killed}} = Jobs.output(id, job_id)
    Enum.each(pids, &assert_gone/1)
    assert {:error, :finished} = Jobs.kill(id, job_id)
    assert {:error, :unknown} = Jobs.kill(id, "j9")
    refute_receive {:job, :finished, _}
  end

  @tag jobs_opts: [job_timeout: 100]
  test "job timeout ends a job", %{context: context} do
    {:ok, job_id} = Jobs.start_shell(context, "sleep 5")

    assert_receive {:job, :finished, %{id: ^job_id, status: :timeout}}
  end

  test "keeps the buffer bounded on large output", %{id: id, context: context} do
    {:ok, job_id} = Jobs.start_shell(context, "yes | head -c 3000000")

    assert {:ok, %{status: {:exit, 0}, output: output, truncated?: true}} =
             Jobs.wait(id, job_id, 5_000)

    assert byte_size(output) <= 50_000
    assert String.starts_with?(output, "y\n")
  end

  test "terminate kills running jobs", %{jobs: jobs, context: context} do
    {:ok, job_id} = Jobs.start_shell(context, "sleep 30")
    pids = process_tree(jobs, job_id)

    :ok = GenServer.stop(jobs)
    Enum.each(pids, &assert_gone/1)
  end

  test "stdin is closed", %{id: id, context: context} do
    {:ok, job_id} = Jobs.start_shell(context, "cat")

    assert {:ok, %{status: {:exit, 0}}} = Jobs.wait(id, job_id, 1_000)
  end

  test "lists jobs in start order", %{id: id, context: context} do
    {:ok, _} = Jobs.start_shell(context, "echo one\necho two")
    {:ok, _} = Jobs.start_shell(context, "true")

    assert [%{id: "j1", summary: "echo one"}, %{id: "j2", summary: "true"}] = Jobs.list(id)
    assert {:error, :unknown} = Jobs.output(id, "j9")
  end

  test "runs a script job", %{context: context} do
    assert {:ok, "j1"} = Jobs.start_script(context, ~S|IO.puts("hi"); 1 + 1|)

    assert {:job, :started, "j1", "c1"} = next_job_message()

    assert {:job, :finished, %{kind: :codemode, status: {:exit, 0}, output: "hi\n=> 2"}} =
             next_job_message()
  end

  test "the prompt example returns output excerpts only for jobs with nonzero exits", %{
    context: ctx,
    id: id
  } do
    {:ok, _} = Jobs.start_shell(ctx, "echo passed")
    {:ok, failed} = Jobs.start_shell(ctx, "printf 'noise\\nfirst\\nsecond\\nlast\\n'; exit 2")
    assert_receive {:job, :finished, %{status: {:exit, 0}}}
    assert_receive {:job, :finished, %{status: {:exit, 2}}}

    prompt = Yach.Prompt.system(nil, ctx.cwd, [], [], ["codemode", "jobs"])
    [code] = Regex.run(~r/```elixir\n(.*?)\n```/s, prompt, capture: :all_but_first)
    {:ok, script} = Jobs.start_script(ctx, code)

    for action <- ["list", "output"] do
      assert_receive {:"$gen_call", from,
                      {:nested_tool, ^script, "jobs", %{"action" => ^action} = args}}

      GenServer.reply(from, Yach.Tools.Jobs.call(args, ctx))
    end

    assert {:ok, %{status: {:exit, 0}, output: output}} = Jobs.wait(id, script, 5_000)
    assert output == ~s(=> [{"#{failed}", ["first", "second", "last"]}])
  end

  test "a script's first nested call follows the started notice", %{context: context} do
    {:ok, job_id} = Jobs.start_script(context, ~S|Tools.call("jobs", %{"action" => "list"})|)

    assert {:job, :started, ^job_id, "c1"} = next_message()
    assert {:"$gen_call", from, {:nested_tool, ^job_id, "jobs", _arguments}} = next_message()
    GenServer.reply(from, {:ok, "none"})
  end

  @tag jobs_opts: [job_timeout: 100]
  test "a script that overruns ends in timeout", %{context: context} do
    {:ok, job_id} = Jobs.start_script(context, ~S|Enum.reduce(1..100_000_000, 0, &+/2)|)

    assert_receive {:job, :finished, %{id: ^job_id, status: :timeout}}, 1_000
  end

  test "a failing script ends in error", %{context: context} do
    {:ok, job_id} = Jobs.start_script(context, ~S|raise "boom"|)

    assert_receive {:job, :finished, %{id: ^job_id, status: :error, output: output}}
    assert output =~ "boom"
  end

  test "kill stops a script", %{id: id, jobs: jobs, context: context} do
    code = ~S"""
    for _ <- 1..1_000_000, do: Tools.call("jobs", %{"action" => "list"})
    """

    {:ok, job_id} = Jobs.start_script(context, code)

    for _ <- 1..2 do
      assert_receive {:"$gen_call", from, {:nested_tool, ^job_id, "jobs", arguments}}, 1_000
      GenServer.reply(from, Yach.Tools.Jobs.call(arguments, context))
    end

    %{pid: pid} = :sys.get_state(jobs).jobs[job_id].task
    ref = Process.monitor(pid)
    assert :ok = Jobs.kill(id, job_id)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
    assert {:ok, %{status: :killed}} = Jobs.output(id, job_id)
    refute_receive {:job, :finished, _}
  end

  test "job timeout stops a script", %{jobs: jobs, context: context} do
    {:ok, job_id} = Jobs.start_script(context, ~S|Tools.call("jobs", %{"action" => "list"})|)
    %{pid: pid} = :sys.get_state(jobs).jobs[job_id].task
    ref = Process.monitor(pid)

    send(jobs, {:job_timeout, job_id})
    assert_receive {:job, :finished, %{id: ^job_id, status: :timeout}}
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
  end

  test "terminate kills running scripts", %{jobs: jobs, context: context} do
    {:ok, job_id} = Jobs.start_script(context, ~S|Tools.call("jobs", %{"action" => "list"})|)
    %{pid: pid} = :sys.get_state(jobs).jobs[job_id].task
    ref = Process.monitor(pid)

    :ok = GenServer.stop(jobs)
    assert_receive {:DOWN, ^ref, :process, ^pid, :shutdown}
  end

  describe "task jobs" do
    test "stream emitted output and finish with the run's result", %{id: id, context: context} do
      test_pid = self()

      run = fn emit ->
        emit.("task t1 working\n")
        send(test_pid, {:emitted, self()})
        receive do: (:go -> :ok)
        {:ok, "task t1 completed"}
      end

      assert {:ok, job_id} = Jobs.start_task(context, :a2a, "research: go", run, fn -> :ok end)
      assert {:job, :started, ^job_id, "c1"} = next_job_message()
      assert_receive {:emitted, pid}

      assert {:ok, %{status: :running, output: "task t1 working\n", kind: :a2a}} =
               Jobs.output(id, job_id)

      send(pid, :go)

      assert {:job, :finished, %{id: ^job_id, status: {:exit, 0}, output: output}} =
               next_job_message()

      assert output == "task t1 working\ntask t1 completed"

      assert {:ok, list} = Yach.Tools.Jobs.call(%{"action" => "list"}, context)
      assert list =~ "job #{job_id} (a2a)"
    end

    test "an error result finishes with :error", %{context: context} do
      {:ok, job_id} =
        Jobs.start_task(context, :a2a, "x", fn _emit -> {:error, "agent failed"} end, fn ->
          :ok
        end)

      assert {:job, :started, ^job_id, _} = next_job_message()

      assert {:job, :finished, %{id: ^job_id, status: :error, output: "agent failed"}} =
               next_job_message()
    end

    test "kill stops the task and runs on_stop once", %{id: id, context: context} do
      test_pid = self()
      on_stop = fn -> send(test_pid, :stopped) end

      {:ok, job_id} =
        Jobs.start_task(context, :a2a, "x", fn _ -> Process.sleep(:infinity) end, on_stop)

      assert :ok = Jobs.kill(id, job_id)
      assert {:ok, %{status: :killed}} = Jobs.output(id, job_id)
      assert_receive :stopped
      refute_receive :stopped
    end

    @tag jobs_opts: [job_timeout: 100]
    test "a timeout runs on_stop once", %{id: id, context: context} do
      test_pid = self()
      on_stop = fn -> send(test_pid, :stopped) end

      {:ok, job_id} =
        Jobs.start_task(context, :a2a, "x", fn _ -> Process.sleep(:infinity) end, on_stop)

      assert_receive :stopped, 1_000
      assert {:ok, %{status: :timeout}} = Jobs.output(id, job_id)
      refute_receive :stopped
    end

    test "a long emitted line never hides the result", %{context: context} do
      for result <- ["done\n", "first\nsecond\n"] do
        run = fn emit ->
          emit.(String.duplicate("a", 50_000))
          {:ok, result}
        end

        {:ok, job_id} = Jobs.start_task(context, :a2a, "x", run, fn -> :ok end)
        assert {:job, :started, ^job_id, _} = next_job_message()
        assert {:job, :finished, %{output: output, truncated?: true}} = next_job_message()
        assert String.ends_with?(output, result)
      end
    end

    test "a result that fills the buffer still marks dropped output", %{context: context} do
      run = fn emit ->
        emit.("x")
        {:ok, String.duplicate("r", 50_000)}
      end

      {:ok, job_id} = Jobs.start_task(context, :a2a, "x", run, fn -> :ok end)
      assert {:job, :started, ^job_id, _} = next_job_message()
      assert {:job, :finished, %{output: output, truncated?: true}} = next_job_message()
      assert output == String.duplicate("r", 50_000)
    end

    test "a huge result keeps valid UTF-8", %{context: context} do
      result = String.duplicate("€", 40_000)

      {:ok, job_id} =
        Jobs.start_task(context, :a2a, "x", fn _ -> {:ok, result} end, fn -> :ok end)

      assert {:job, :started, ^job_id, _} = next_job_message()
      assert {:job, :finished, %{output: output, truncated?: true}} = next_job_message()
      assert String.valid?(output)
      assert byte_size(output) <= 50_000
    end

    test "kill does not wait for a run that traps exits", %{id: id, context: context} do
      test_pid = self()

      run = fn _emit ->
        Process.flag(:trap_exit, true)
        send(test_pid, :trapping)
        Process.sleep(:infinity)
      end

      {:ok, job_id} = Jobs.start_task(context, :a2a, "x", run, fn -> :ok end)
      assert_receive :trapping
      {elapsed, :ok} = :timer.tc(fn -> Jobs.kill(id, job_id) end, :millisecond)
      assert elapsed < 500
    end

    @tag :capture_log
    test "on_stop failure is contained", %{id: id, jobs: jobs, context: context} do
      for on_stop <- [fn -> raise "boom" end, fn -> Process.sleep(30_000) end] do
        {:ok, job_id} =
          Jobs.start_task(context, :a2a, "x", fn _ -> Process.sleep(:infinity) end, on_stop)

        {elapsed, :ok} = :timer.tc(fn -> Jobs.kill(id, job_id) end, :millisecond)
        assert elapsed < 100
      end

      Process.sleep(50)
      assert Process.alive?(jobs)
      assert length(Jobs.list(id)) == 2
    end
  end

  defp next_job_message do
    receive do
      {:job, _, _} = message -> message
      {:job, _, _, _} = message -> message
    after
      1_000 -> flunk("no job message")
    end
  end

  defp next_message do
    receive do
      message -> message
    after
      1_000 -> flunk("no message")
    end
  end

  defp process_tree(jobs, job_id) do
    os_pid = :sys.get_state(jobs).jobs[job_id].os_pid
    [os_pid | children(os_pid, 50)]
  end

  defp children(os_pid, attempts) do
    case System.cmd("pgrep", ["-P", Integer.to_string(os_pid)]) do
      {"", _} when attempts > 0 ->
        Process.sleep(10)
        children(os_pid, attempts - 1)

      {out, 0} ->
        out |> String.split() |> Enum.map(&String.to_integer/1)
    end
  end

  defp assert_gone(os_pid, attempts \\ 100) do
    case System.cmd("kill", ["-0", Integer.to_string(os_pid)], stderr_to_stdout: true) do
      {_, 0} when attempts > 0 ->
        Process.sleep(10)
        assert_gone(os_pid, attempts - 1)

      {_, code} ->
        assert code != 0, "process #{os_pid} is still running"
    end
  end
end
