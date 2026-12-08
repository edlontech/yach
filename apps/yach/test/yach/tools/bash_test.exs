defmodule Yach.Tools.BashTest do
  use ExUnit.Case, async: true

  alias Yach.Session.Jobs
  alias Yach.Tools.Bash

  @tag :tmp_dir
  test "returns output and exit status in the session directory", %{tmp_dir: cwd} do
    ctx = %{session_id: "s", tool_call_id: "c", cwd: cwd}
    assert {:ok, "hi\n"} = Bash.call(%{"command" => "echo hi"}, ctx)
    assert {:ok, "\n[exit 3]"} = Bash.call(%{"command" => "exit 3"}, ctx)
    assert {:ok, output} = Bash.call(%{"command" => "pwd"}, ctx)
    assert String.trim(output) == cwd
  end

  @tag :tmp_dir
  test "keeps only the tail of long output and saves the whole of it", %{tmp_dir: cwd} do
    ctx = %{session_id: "s", tool_call_id: "c", cwd: cwd}
    assert {:ok, out} = Bash.call(%{"command" => "seq 1 2500"}, ctx)

    assert [_, path] =
             Regex.run(
               ~r/\A\[output truncated: showing last 2000 of 2500 lines; full output: (.+)\]\n501\n/,
               out
             )

    assert String.ends_with?(out, "2500\n")
    assert File.read!(path) == Enum.map_join(1..2500, &"#{&1}\n")
    File.rm!(path)
  end

  @tag :tmp_dir
  test "timeout_s kills the command's process tree and keeps its output", %{tmp_dir: cwd} do
    ctx = %{session_id: "s", tool_call_id: "c", cwd: cwd}
    command = "echo started; sleep 30 & echo $! > pid; wait"

    assert {:ok, "started\n\n[killed after 1s timeout]"} =
             Bash.call(%{"command" => command, "timeout_s" => 1}, ctx)

    sleep = cwd |> Path.join("pid") |> File.read!() |> String.trim()
    assert wait_for(fn -> not alive?(sleep) end)
  end

  @tag :tmp_dir
  test "timeout_s kills a process tree that ignores SIGTERM", %{tmp_dir: cwd} do
    ctx = %{session_id: "s", tool_call_id: "c", cwd: cwd}
    command = "trap '' TERM; sleep 30 & echo $! > pid; wait"
    task = Task.async(fn -> Bash.call(%{"command" => command, "timeout_s" => 1}, ctx) end)

    assert {:ok, "\n[killed after 1s timeout]"} = Task.await(task, 5_000)
    sleep = cwd |> Path.join("pid") |> File.read!() |> String.trim()
    assert wait_for(fn -> not alive?(sleep) end)
  end

  @tag :tmp_dir
  test "rejects a bad timeout_s without running the command", %{tmp_dir: cwd} do
    ctx = %{session_id: "s", tool_call_id: "c", cwd: cwd}

    for bad <- [0, -1, 1.5, "10"] do
      assert {:error, "timeout_s must be" <> _} =
               Bash.call(%{"command" => "touch ran", "timeout_s" => bad}, ctx)
    end

    refute File.exists?(Path.join(cwd, "ran"))
  end

  @tag :tmp_dir
  test "closes stdin so a command that reads it finishes instead of hanging", %{tmp_dir: cwd} do
    ctx = %{session_id: "s", tool_call_id: "c", cwd: cwd}
    task = Task.async(fn -> Bash.call(%{"command" => "cat"}, ctx) end)
    assert Task.await(task, 5_000) == {:ok, ""}
  end

  @tag :tmp_dir
  test "keeps stderr, pipelines and the exit status", %{tmp_dir: cwd} do
    ctx = %{session_id: "s", tool_call_id: "c", cwd: cwd}
    File.write!(Path.join(cwd, "a.txt"), "needle\n")
    assert {:ok, "boom\n\n[exit 3]"} = Bash.call(%{"command" => "echo boom >&2; exit 3"}, ctx)
    assert {:ok, output} = Bash.call(%{"command" => "ls | head -20"}, ctx)
    assert output =~ "a.txt"
  end

  @tag :tmp_dir
  test "stopping the tool task kills the command's process tree", %{tmp_dir: cwd} do
    ctx = %{session_id: "s", tool_call_id: "c", cwd: cwd}
    tasks = start_supervised!(Task.Supervisor)
    pid_file = Path.join(cwd, "pid")
    command = "sleep 30 & echo $! > pid; wait"
    task = Task.Supervisor.async_nolink(tasks, fn -> Bash.call(%{"command" => command}, ctx) end)

    sleep = wait_for(fn -> with {:ok, pid} <- File.read(pid_file), do: String.trim(pid) end)
    assert alive?(sleep)
    :ok = Task.Supervisor.terminate_child(tasks, task.pid)
    assert wait_for(fn -> not alive?(sleep) end)
  end

  defp alive?(os_pid),
    do: match?({_, 0}, System.cmd("kill", ["-0", os_pid], stderr_to_stdout: true))

  defp wait_for(fun, tries \\ 100) do
    case fun.() do
      result when result not in [nil, false, ""] and not is_tuple(result) -> result
      _ when tries > 0 -> Process.sleep(20) && wait_for(fun, tries - 1)
      _ -> flunk("condition never held")
    end
  end

  @tag :tmp_dir
  test "starts a background job", %{tmp_dir: cwd} do
    id = "bash-#{System.unique_integer([:positive])}"
    start_supervised!({Yach.Session.Jobs, session: %{id: id}})
    ctx = %{session_id: id, tool_call_id: "c", cwd: cwd, server: self()}
    started = System.monotonic_time(:millisecond)

    assert {:ok, "job j1 started (bash): sleep 1. Use the jobs tool" <> _} =
             Bash.call(%{"command" => "sleep 1", "background" => true}, ctx)

    assert System.monotonic_time(:millisecond) - started < 500
    assert [%{status: :running}] = Jobs.list(id)
    assert_receive {:job, :started, "j1", "c"}
    refute_receive {:job, :started, _, _}
  end

  @tag :tmp_dir
  test "uses the job's first-line summary capped at 80 characters", %{tmp_dir: cwd} do
    id = "bash-summary-#{System.unique_integer([:positive])}"
    start_supervised!({Yach.Session.Jobs, session: %{id: id}})
    ctx = %{session_id: id, tool_call_id: "c", cwd: cwd, server: self()}
    command = "#" <> String.duplicate("x", 100) <> "\necho hi"
    assert {:ok, text} = Bash.call(%{"command" => command, "background" => true}, ctx)
    {:ok, job} = Jobs.output(id, "j1")
    assert String.length(job.summary) == 80

    assert text ==
             "job j1 started (bash): #{job.summary}. Use the jobs tool to check it; you will be notified when it finishes."
  end

  test "exposes a manual tool with string-keyed schema" do
    spec = Bash.spec()
    assert spec.function == nil
    assert spec.parameters["required"] == ["command"]
    assert Map.has_key?(spec.parameters["properties"], "command")
    assert spec.parameters["properties"]["background"] == %{"type" => "boolean"}
  end
end
