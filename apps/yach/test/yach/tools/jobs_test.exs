defmodule Yach.Tools.JobsTest do
  use ExUnit.Case, async: true

  alias Yach.Session.Jobs, as: SessionJobs
  alias Yach.Tools.Jobs

  @moduletag :tmp_dir

  setup %{tmp_dir: cwd} = tags do
    id = "jobs-tool-#{System.unique_integer([:positive])}"
    start_supervised!({SessionJobs, [session: %{id: id}] ++ Map.get(tags, :jobs_opts, [])})
    %{context: %{session_id: id, cwd: cwd, server: self(), tool_call_id: "c1"}}
  end

  test "rejects a missing id and an unknown action", %{context: ctx} do
    for action <- ["output", "wait", "kill"] do
      assert {:error, "missing id"} = Jobs.call(%{"action" => action}, ctx)
    end

    assert {:error, "unknown action"} = Jobs.call(%{"action" => "dance", "id" => "j1"}, ctx)
  end

  test "wait reports a still running job", %{context: ctx} do
    {:ok, "j1"} = SessionJobs.start_shell(ctx, "sleep 10")
    assert {:ok, "job j1 (bash) running 0s: sleep 10"} = Jobs.call(%{"action" => "list"}, ctx)
    assert {:ok, "[job j1 running 0s]\n"} = Jobs.call(%{"action" => "output", "id" => "j1"}, ctx)
    now = System.monotonic_time(:millisecond)
    ctx = Map.put(ctx, :deadline_ms, now + 3_500)
    assert {:ok, text} = Jobs.call(%{"action" => "wait", "id" => "j1"}, ctx)
    assert System.monotonic_time(:millisecond) - now < 2_000
    assert text =~ "[job j1 still running after 1s, call wait again or continue]"
    refute_receive {:job, :closed, _, _}
  end

  @tag jobs_opts: [job_timeout: 100]
  test "renders timeout consistently", %{context: ctx} do
    {:ok, "j1"} = SessionJobs.start_shell(ctx, "sleep 10")

    assert {:ok, "[job j1 finished: timeout]\n"} =
             Jobs.call(%{"action" => "wait", "id" => "j1"}, ctx)

    assert_receive {:job, :closed, "j1", "c1"}

    assert {:ok, "job j1 (bash) timeout, 0s ago: sleep 10"} =
             Jobs.call(%{"action" => "list"}, ctx)

    assert Jobs.status_text(:error) == "error"
    assert Jobs.status_text(:killed) == "killed"
    assert Jobs.status_text({:exit, 3}) == "exit 3"
  end

  test "caps output and marks a truncated job buffer", %{context: ctx} do
    {:ok, "j1"} = SessionJobs.start_shell(ctx, "seq 1 100000")
    assert {:ok, text} = Jobs.call(%{"action" => "wait", "id" => "j1"}, ctx)
    assert text =~ "[job j1 finished: exit 0]\n[output truncated]\n[output truncated:"
    assert String.ends_with?(text, "100000\n")
    assert byte_size(text) < 50_000
  end

  test "exposes the jobs schema" do
    spec = Jobs.spec()
    assert spec.name == "jobs"
    assert spec.function == nil
    assert spec.parameters["required"] == ["action"]
    assert spec.parameters["properties"]["action"]["enum"] == ["list", "output", "wait", "kill"]
    assert spec.parameters["properties"]["id"] == %{"type" => "string"}
  end

  test "kills and reports errors", %{context: ctx} do
    {:ok, "j1"} = SessionJobs.start_shell(ctx, "sleep 10")
    assert {:ok, "job j1 killed"} = Jobs.call(%{"action" => "kill", "id" => "j1"}, ctx)
    assert_receive {:job, :closed, "j1", "c1"}

    assert {:error, "job j1 already finished"} =
             Jobs.call(%{"action" => "kill", "id" => "j1"}, ctx)

    refute_receive {:job, :closed, _, _}

    for action <- ["output", "wait", "kill"] do
      assert {:error, "unknown job j9"} = Jobs.call(%{"action" => action, "id" => "j9"}, ctx)
    end
  end

  test "lists, reads and waits", %{context: ctx} do
    assert {:ok, "no jobs"} = Jobs.call(%{"action" => "list"}, ctx)
    {:ok, "j1"} = SessionJobs.start_shell(ctx, "echo hi")
    assert {:ok, listing} = Jobs.call(%{"action" => "list"}, ctx)
    assert listing =~ "job j1 (bash)"

    assert {:ok, "[job j1 finished: exit 0]\nhi\n"} =
             Jobs.call(%{"action" => "wait", "id" => "j1"}, ctx)

    assert_receive {:job, :closed, "j1", "c1"}

    assert {:ok, "[job j1 finished: exit 0]\nhi\n"} =
             Jobs.call(%{"action" => "output", "id" => "j1"}, ctx)

    assert {:ok, "job j1 (bash) exit 0, 0s ago: echo hi"} =
             Jobs.call(%{"action" => "list"}, ctx)
  end
end
