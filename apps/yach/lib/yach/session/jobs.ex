defmodule Yach.Session.Jobs do
  @moduledoc """
  Runs a session's background jobs and keeps their output.

  A shell job runs `sh -c` through a port with stdin closed and stderr merged
  into stdout. A script job runs `Codemode.run/2` in a session
  task, with the job id as the parent of its nested calls. This process sends
  the session server `{:job, :started, id, call_id}` and, when a job ends with
  no live waiter, `{:job, :finished, job}`, so the two arrive in order;
  `:started` also precedes a script's first nested call. A task job
  (`start_task/5`) runs a function in a session task; output it emits is
  buffered like shell output, and its result is appended. When a task job is
  killed or times out its `on_stop` function runs once, in a separate session
  task, so a slow or failing `on_stop` never holds this process up. A killed
  job sends no `:finished`. Running jobs end after `job_timeout` and are
  killed when this process stops. The last 20 finished jobs are kept.
  """
  use GenServer

  alias Yach.Session.Registry
  alias Yach.Tools.Codemode

  @type status :: :running | {:exit, non_neg_integer()} | :error | :killed | :timeout
  @type job :: %{
          id: String.t(),
          kind: :bash | :codemode | :a2a,
          summary: String.t(),
          status: status(),
          output: String.t(),
          truncated?: boolean(),
          started_at: integer(),
          call_id: String.t()
        }

  @public [:id, :kind, :summary, :status, :output, :truncated?, :started_at, :call_id]
  @kept_finished 20
  @buffer_limit 100_000
  @buffer_keep 50_000
  @kill_delay 1_000

  @doc "Starts the background job manager, registered under the session id."
  def start_link(opts) do
    session = Keyword.fetch!(opts, :session)
    GenServer.start_link(__MODULE__, opts, name: Registry.via({:jobs, session.id}))
  end

  @doc "Starts `command` in the background; `context.server` receives `{:job, :started, id, call_id}`."
  @spec start_shell(Yach.Tool.context(), String.t()) :: {:ok, String.t()}
  def start_shell(context, command),
    do: GenServer.call(via(context.session_id), {:shell, context, command})

  @doc "Runs codemode `code` in the background; `context.server` receives `{:job, :started, id, call_id}`."
  @spec start_script(Yach.Tool.context(), String.t()) :: {:ok, String.t()}
  def start_script(context, code),
    do: GenServer.call(via(context.session_id), {:script, context, code})

  @doc """
  Runs `run.(emit)` in the background as a job of `kind`, listed with
  `summary`. `emit.(chunk)` appends to the job's output; `run` returns
  `{:ok, text}` or `{:error, text}`, appended as the job ends. `on_stop` runs
  once if the job is killed or times out. `context.server` receives
  `{:job, :started, id, call_id}`.
  """
  @spec start_task(
          Yach.Tool.context(),
          :a2a,
          String.t(),
          ((String.t() -> :ok) -> {:ok, String.t()} | {:error, String.t()}),
          (-> any())
        ) :: {:ok, String.t()}
  def start_task(context, kind, summary, run, on_stop),
    do: GenServer.call(via(context.session_id), {:task, context, kind, summary, run, on_stop})

  @doc "Returns running and retained finished jobs with their buffered output, oldest first."
  @spec list(String.t()) :: [job()]
  def list(session_id), do: GenServer.call(via(session_id), :list)

  @doc "Returns `{:ok, job}` with buffered output, or `{:error, :unknown}` if the job is not retained."
  @spec output(String.t(), String.t()) :: {:ok, job()} | {:error, :unknown}
  def output(session_id, id), do: GenServer.call(via(session_id), {:output, id})

  @doc "Waits up to `timeout_ms` for job `id` to end; a job still running is returned as is."
  @spec wait(String.t(), String.t(), pos_integer()) :: {:ok, job()} | {:error, :unknown}
  def wait(session_id, id, timeout_ms),
    do: GenServer.call(via(session_id), {:wait, id, timeout_ms}, :infinity)

  @doc "Stops a running job and returns `:ok`, or an error if the job is unknown or already finished."
  @spec kill(String.t(), String.t()) :: :ok | {:error, :unknown | :finished}
  def kill(session_id, id), do: GenServer.call(via(session_id), {:kill, id})

  defp via(session_id), do: Registry.via({:jobs, session_id})

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    session = Keyword.fetch!(opts, :session)

    {:ok,
     %{
       job_timeout:
         Keyword.get_lazy(opts, :job_timeout, fn -> Yach.Settings.get("jobs.timeout") end),
       tasks: Registry.via({:tasks, session.id}),
       next: 1,
       jobs: %{},
       handles: %{},
       waiters: %{},
       finished: []
     }}
  end

  @impl true
  def handle_call({:shell, context, command}, _from, state) do
    {port, os_pid} = open_shell(command, context.cwd)
    id = announce(state, context)
    register(state, context, id, :bash, command, %{port: port, os_pid: os_pid})
  end

  def handle_call({:script, context, code}, _from, state) do
    id = announce(state, context)
    deadline = System.monotonic_time(:millisecond) + state.job_timeout
    target = %{server: context.server, parent_id: id, deadline_ms: deadline}

    task =
      Task.Supervisor.async_nolink(state.tasks, fn ->
        Codemode.run(code, target)
      end)

    register(state, context, id, :codemode, code, %{task: task})
  end

  def handle_call({:task, context, kind, summary, run, on_stop}, _from, state) do
    id = announce(state, context)
    jobs = self()

    emit = fn chunk ->
      send(jobs, {:job_output, id, chunk})
      :ok
    end

    # Killed outright: `on_stop` does the cleanup, so a run that traps exits
    # cannot hold up `kill/2`.
    task = Task.Supervisor.async_nolink(state.tasks, fn -> run.(emit) end, shutdown: :brutal_kill)
    register(state, context, id, kind, summary, %{task: task, on_stop: on_stop})
  end

  def handle_call(:list, _from, state) do
    jobs =
      state.jobs
      |> Map.values()
      |> Enum.sort_by(&String.to_integer(String.trim_leading(&1.id, "j")))
      |> Enum.map(&public/1)

    {:reply, jobs, state}
  end

  def handle_call({:output, id}, _from, state) do
    case state.jobs do
      %{^id => job} -> {:reply, {:ok, public(job)}, state}
      _ -> {:reply, {:error, :unknown}, state}
    end
  end

  def handle_call({:wait, id, timeout_ms}, from, state) do
    case state.jobs do
      %{^id => %{status: :running}} ->
        Process.send_after(self(), {:wait_timeout, id, from}, timeout_ms)
        {:noreply, update_in(state.waiters[id], &[from | &1 || []])}

      %{^id => job} ->
        {:reply, {:ok, public(job)}, state}

      _ ->
        {:reply, {:error, :unknown}, state}
    end
  end

  def handle_call({:kill, id}, _from, state) do
    case state.jobs do
      %{^id => %{status: :running} = job} ->
        stop(job, state)
        run_on_stop(job, state)
        {:reply, :ok, finish(state, id, :killed, false)}

      %{^id => _job} ->
        {:reply, {:error, :finished}, state}

      _ ->
        {:reply, {:error, :unknown}, state}
    end
  end

  @impl true
  def handle_info({port, {:data, chunk}}, state) when is_map_key(state.handles, port) do
    id = state.handles[port]
    {:noreply, update_in(state.jobs[id], &cut(%{&1 | output: &1.output <> chunk}, @buffer_limit))}
  end

  def handle_info({port, {:exit_status, code}}, state) when is_map_key(state.handles, port) do
    {:noreply, finish(state, state.handles[port], {:exit, code}, true)}
  end

  def handle_info({:job_output, id, chunk}, state) do
    case state.jobs do
      %{^id => %{status: :running}} ->
        {:noreply,
         update_in(state.jobs[id], &cut(%{&1 | output: &1.output <> chunk}, @buffer_limit))}

      _finished ->
        {:noreply, state}
    end
  end

  def handle_info({ref, result}, state) when is_map_key(state.handles, ref) do
    id = state.handles[ref]

    {status, text} =
      case result do
        {:ok, text} -> {{:exit, 0}, text}
        {:error, text} -> {:error, text}
      end

    state = update_in(state.jobs[id], &result_output(&1, text))
    {:noreply, finish(state, id, status, true)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state)
      when is_map_key(state.handles, ref) do
    id = state.handles[ref]
    state = put_in(state.jobs[id].output, inspect(reason))
    {:noreply, finish(state, id, :error, true)}
  end

  def handle_info({:job_timeout, id}, state) do
    case state.jobs do
      %{^id => %{status: :running} = job} ->
        stop(job, state)
        run_on_stop(job, state)
        {:noreply, finish(state, id, :timeout, true)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:wait_timeout, id, from}, state) do
    waiters = Map.get(state.waiters, id, [])

    if from in waiters do
      GenServer.reply(from, {:ok, public(state.jobs[id])})
      {:noreply, put_in(state.waiters[id], List.delete(waiters, from))}
    else
      {:noreply, state}
    end
  end

  def handle_info({port, _message}, state) when is_port(port), do: {:noreply, state}
  def handle_info({ref, _result}, state) when is_reference(ref), do: {:noreply, state}
  def handle_info({:EXIT, port, _reason}, state) when is_port(port), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    for {_id, %{status: :running} = job} <- state.jobs, do: stop(job, state)
  end

  # Sent before a script starts, so it reaches the server ahead of the
  # script's first nested call.
  defp announce(state, context) do
    id = "j#{state.next}"
    send(context.server, {:job, :started, id, context.tool_call_id})
    id
  end

  defp register(state, context, id, kind, source, fields) do
    job =
      Map.merge(fields, %{
        id: id,
        kind: kind,
        summary: source |> String.split("\n", parts: 2) |> hd() |> String.slice(0, 80),
        status: :running,
        output: "",
        truncated?: false,
        started_at: System.monotonic_time(:millisecond),
        call_id: context.tool_call_id,
        server: context.server,
        timer: Process.send_after(self(), {:job_timeout, id}, state.job_timeout)
      })

    state = %{
      state
      | next: state.next + 1,
        jobs: Map.put(state.jobs, id, job),
        handles: Map.put(state.handles, handle(job), id)
    }

    {:reply, {:ok, id}, state}
  end

  defp handle(%{port: port}), do: port
  defp handle(%{task: task}), do: task.ref

  defp finish(state, id, status, notify?) do
    job = state.jobs[id]
    Process.cancel_timer(job.timer)
    if is_map_key(job, :task), do: Process.demonitor(job.task.ref, [:flush])
    job = cut(%{job | status: status}, @buffer_keep)
    {waiters, all_waiters} = Map.pop(state.waiters, id, [])
    live = Enum.filter(waiters, fn {pid, _tag} -> Process.alive?(pid) end)

    if live == [] and notify?,
      do: send(job.server, {:job, :finished, public(job)}),
      else: Enum.each(live, &GenServer.reply(&1, {:ok, public(job)}))

    {kept, dropped} = Enum.split([id | state.finished], @kept_finished)

    %{
      state
      | jobs: state.jobs |> Map.put(id, job) |> Map.drop(dropped),
        handles: Map.delete(state.handles, handle(job)),
        waiters: all_waiters,
        finished: kept
    }
  end

  # A script's result is its whole output; a task job's result follows what
  # it emitted.
  # The result is kept whole when it fits the retained buffer; the emitted
  # output before it is trimmed to make room.
  defp result_output(%{kind: :codemode} = job, text), do: %{job | output: text}

  defp result_output(job, text) do
    room = @buffer_keep - byte_size(text)

    cond do
      room < 0 -> cut(%{job | output: text}, @buffer_keep)
      byte_size(job.output) <= room -> %{job | output: job.output <> text}
      true -> %{job | output: last_bytes(job.output, room) <> text, truncated?: true}
    end
  end

  defp last_bytes(text, n),
    do: drop_continuation(binary_part(text, byte_size(text) - n, n))

  defp run_on_stop(%{on_stop: on_stop}, state) do
    Task.Supervisor.start_child(state.tasks, on_stop)
  catch
    :exit, _reason -> :ok
  end

  defp run_on_stop(_job, _state), do: :ok

  # A task supervisor that already stopped took its tasks with it.
  defp stop(%{task: task}, state) do
    Task.Supervisor.terminate_child(state.tasks, task.pid)
  catch
    :exit, _reason -> :ok
  end

  defp stop(job, _state), do: stop_os_process(job)

  # NOTE: processes that detach (setsid, nohup &) leave the tree and can survive.
  defp stop_os_process(job) do
    kill_tree(job.os_pid)
    Port.close(job.port)
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Opens `sh -c command` in `cwd` on a port owned by the caller, with stdin
  closed and stderr merged into stdout. Returns the port and the shell's OS pid.
  With the `tools.hide_secret_env` setting on, variables whose name contains
  KEY, SECRET or TOKEN are left out of the command's environment.
  """
  @spec open_shell(String.t(), Path.t()) :: {port(), non_neg_integer() | nil}
  def open_shell(command, cwd) do
    port =
      Port.open({:spawn_executable, System.find_executable("sh")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :use_stdio,
        :hide,
        args: ["-c", "(#{command}\n) </dev/null"],
        cd: cwd,
        env: hidden_env()
      ])

    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} -> {port, os_pid}
      nil -> {port, nil}
    end
  end

  # Not a security boundary: it keeps keys out of command output the model
  # reads, for people who ask for that.
  defp hidden_env do
    if Yach.Settings.get("tools.hide_secret_env") do
      for {name, _value} <- System.get_env(),
          upper = String.upcase(name),
          Enum.any?(~w(KEY SECRET TOKEN), &String.contains?(upper, &1)),
          do: {String.to_charlist(name), false}
    else
      []
    end
  end

  @doc """
  Sends SIGTERM to `os_pid` and all its descendants, then SIGKILL to the same
  processes after #{@kill_delay}ms, so a command that ignores SIGTERM still
  stops. Returns without waiting for the SIGKILL.
  """
  @spec kill_tree(non_neg_integer() | nil) :: :ok
  def kill_tree(nil), do: :ok

  # NOTE: a pid that exits and is reused by the OS within the delay gets SIGKILL.
  def kill_tree(os_pid) do
    pids = os_pid |> tree() |> Enum.map(&Integer.to_string/1)
    signal("-TERM", pids)

    spawn(fn ->
      Process.sleep(@kill_delay)
      signal("-KILL", pids)
    end)

    :ok
  end

  defp signal(name, pids), do: System.cmd("kill", [name | pids], stderr_to_stdout: true)

  defp tree(os_pid) do
    {children, _status} = System.cmd("pgrep", ["-P", Integer.to_string(os_pid)])
    [os_pid | children |> String.split() |> Enum.flat_map(&tree(String.to_integer(&1)))]
  end

  # NOTE: after a cut, Yach.Tool.Output.tail/1 undercounts the job's total lines.
  defp cut(%{output: output} = job, limit) when byte_size(output) > limit do
    rest = binary_part(output, byte_size(output) - @buffer_keep, @buffer_keep)

    # Start at a line when the kept tail holds more than one; otherwise at a
    # character, so a single long line is never dropped or split mid-character.
    rest =
      case :binary.match(rest, "\n") do
        {at, 1} when at + 1 < byte_size(rest) ->
          binary_part(rest, at + 1, byte_size(rest) - at - 1)

        _single_line ->
          drop_continuation(rest)
      end

    %{job | output: rest, truncated?: true}
  end

  defp cut(job, _limit), do: job

  defp drop_continuation(<<0b10::2, _::6, rest::binary>>), do: drop_continuation(rest)
  defp drop_continuation(text), do: text

  defp public(job), do: Map.take(job, @public)
end
