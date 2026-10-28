defmodule Yach.Session.Jobs do
  @moduledoc """
  Runs a session's background jobs and keeps their output.

  A shell job runs `sh -c` through a port with stdin closed and stderr merged
  into stdout. This process sends the session server `{:job, :started, id,
  call_id}` and, when a job ends with no live waiter, `{:job, :finished, job}`,
  so the two arrive in order; a killed job sends no `:finished`. Running jobs
  end after `job_timeout` and are killed when this process stops. The last
  20 finished jobs are kept.
  """
  use GenServer

  alias Yach.Session.Registry

  @type status :: :running | {:exit, non_neg_integer()} | :error | :killed | :timeout
  @type job :: %{
          id: String.t(),
          kind: :bash | :codemode,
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

  def start_link(opts) do
    session = Keyword.fetch!(opts, :session)
    GenServer.start_link(__MODULE__, opts, name: Registry.via({:jobs, session.id}))
  end

  @doc "Starts `command` in the background; `context.server` receives `{:job, :started, id, call_id}`."
  @spec start_shell(Yach.Tool.context(), String.t()) :: {:ok, String.t()}
  def start_shell(context, command),
    do: GenServer.call(via(context.session_id), {:shell, context, command})

  @spec list(String.t()) :: [job()]
  def list(session_id), do: GenServer.call(via(session_id), :list)

  @spec output(String.t(), String.t()) :: {:ok, job()} | {:error, :unknown}
  def output(session_id, id), do: GenServer.call(via(session_id), {:output, id})

  @doc "Waits up to `timeout_ms` for job `id` to end; a job still running is returned as is."
  @spec wait(String.t(), String.t(), pos_integer()) :: {:ok, job()} | {:error, :unknown}
  def wait(session_id, id, timeout_ms),
    do: GenServer.call(via(session_id), {:wait, id, timeout_ms}, :infinity)

  @spec kill(String.t(), String.t()) :: :ok | {:error, :unknown | :finished}
  def kill(session_id, id), do: GenServer.call(via(session_id), {:kill, id})

  defp via(session_id), do: Registry.via({:jobs, session_id})

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    {:ok,
     %{
       job_timeout: Keyword.get(opts, :job_timeout, 1_800_000),
       next: 1,
       jobs: %{},
       ports: %{},
       waiters: %{},
       finished: []
     }}
  end

  @impl true
  def handle_call({:shell, context, command}, _from, state) do
    id = "j#{state.next}"

    port =
      Port.open({:spawn_executable, System.find_executable("sh")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :use_stdio,
        :hide,
        args: ["-c", "(#{command}\n) </dev/null"],
        cd: context.cwd
      ])

    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, os_pid} -> os_pid
        nil -> nil
      end

    job = %{
      id: id,
      kind: :bash,
      summary: command |> String.split("\n", parts: 2) |> hd() |> String.slice(0, 80),
      status: :running,
      output: "",
      truncated?: false,
      started_at: System.monotonic_time(:millisecond),
      call_id: context.tool_call_id,
      server: context.server,
      port: port,
      os_pid: os_pid,
      timer: Process.send_after(self(), {:job_timeout, id}, state.job_timeout)
    }

    state = %{
      state
      | next: state.next + 1,
        jobs: Map.put(state.jobs, id, job),
        ports: Map.put(state.ports, port, id)
    }

    send(context.server, {:job, :started, id, context.tool_call_id})
    {:reply, {:ok, id}, state}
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
        stop_os_process(job)
        {:reply, :ok, finish(state, id, :killed, false)}

      %{^id => _job} ->
        {:reply, {:error, :finished}, state}

      _ ->
        {:reply, {:error, :unknown}, state}
    end
  end

  @impl true
  def handle_info({port, {:data, chunk}}, state) when is_map_key(state.ports, port) do
    id = state.ports[port]
    {:noreply, update_in(state.jobs[id], &cut(%{&1 | output: &1.output <> chunk}, @buffer_limit))}
  end

  def handle_info({port, {:exit_status, code}}, state) when is_map_key(state.ports, port) do
    {:noreply, finish(state, state.ports[port], {:exit, code}, true)}
  end

  def handle_info({:job_timeout, id}, state) do
    case state.jobs do
      %{^id => %{status: :running} = job} ->
        stop_os_process(job)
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
  def handle_info({:EXIT, port, _reason}, state) when is_port(port), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    for {_id, %{status: :running} = job} <- state.jobs, do: stop_os_process(job)
  end

  defp finish(state, id, status, notify?) do
    job = state.jobs[id]
    Process.cancel_timer(job.timer)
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
        ports: Map.delete(state.ports, job.port),
        waiters: all_waiters,
        finished: kept
    }
  end

  # NOTE: processes that detach (setsid, nohup &) leave the tree and can survive.
  defp stop_os_process(job) do
    if job.os_pid != nil do
      pids = job.os_pid |> tree() |> Enum.map(&Integer.to_string/1)
      System.cmd("kill", ["-TERM" | pids], stderr_to_stdout: true)
    end

    Port.close(job.port)
  rescue
    ArgumentError -> :ok
  end

  defp tree(os_pid) do
    {children, _status} = System.cmd("pgrep", ["-P", Integer.to_string(os_pid)])
    [os_pid | children |> String.split() |> Enum.flat_map(&tree(String.to_integer(&1)))]
  end

  # NOTE: after a cut, Yach.Tool.Output.tail/1 undercounts the job's total lines.
  defp cut(%{output: output} = job, limit) when byte_size(output) > limit do
    rest = binary_part(output, byte_size(output) - @buffer_keep, @buffer_keep)

    rest =
      case :binary.match(rest, "\n") do
        {at, 1} -> binary_part(rest, at + 1, byte_size(rest) - at - 1)
        :nomatch -> rest
      end

    %{job | output: rest, truncated?: true}
  end

  defp cut(job, _limit), do: job

  defp public(job), do: Map.take(job, @public)
end
