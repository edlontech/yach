defmodule Yach.Team do
  @moduledoc """
  Public API for a session's team of agents.

  The caller is identified by its session id; its team is the one named by
  the session's `team_id`, whose `Yach.Team.Server` is started on first use.
  `wait`, `stop` and `roster` only see the caller's descendants.
  """
  import Kernel, except: [spawn: 3]

  alias Yach.Error.Invalid.AgentLimit
  alias Yach.Error.Invalid.AgentNotFound
  alias Yach.Store

  @type handle :: String.t()
  @type result :: %{
          handle: handle(),
          status: :done | :partial | :failed | :cancelled,
          text: String.t(),
          change: nil
        }

  @doc """
  Starts the agent defined as `agent` as a child of `session_id` and hands it
  `task`. Returns once the child has its task; its result later reaches a
  `wait/3` caller or, failing that, the caller's server as
  `{:agent, :result, result}`. `context: :fork` starts the child from the
  caller's history instead of an empty one (the default, `:fresh`).
  """
  @spec spawn(String.t(), String.t(), String.t(), context: :fresh | :fork) ::
          {:ok, handle()} | {:error, AgentNotFound.t() | AgentLimit.t()}
  def spawn(session_id, agent, task, opts \\ []) do
    context = Keyword.get(opts, :context, :fresh)
    GenServer.call(team(session_id), {:spawn, session_id, agent, task, context}, :infinity)
  end

  @doc """
  Waits up to `timeout_ms` for the tasks of `handles` to finish. A result
  taken by a waiter is not sent to the parent. An agent that already
  reported returns its stored result, with text prefixed `[already delivered]`
  when a waiter or the parent already received it, and one still working when
  the time runs out is returned as `{:running, handle}`. A result without a
  final message reads `(no final message; turn ended: <outcome>)`.
  """
  @spec wait(String.t(), [handle()], pos_integer()) ::
          {:ok, [result() | {:running, handle()}]} | {:error, String.t()}
  def wait(session_id, handles, timeout_ms),
    do: GenServer.call(team(session_id), {:wait, session_id, handles, timeout_ms}, :infinity)

  @doc "Stops `handle` and its descendants, deepest first."
  @spec stop(String.t(), handle()) :: :ok | {:error, :unknown}
  def stop(session_id, handle),
    do: GenServer.call(team(session_id), {:stop, session_id, handle}, :infinity)

  @doc """
  The caller's descendants in spawn order, with their `Yach.Usage.totals/1`.
  `status` is the session status, or `:waiting_slot` while its model request
  waits for a generation slot and `:asking` while it has a dialog open.
  """
  @spec roster(String.t()) :: [
          %{
            handle: handle(),
            session_id: String.t(),
            agent: String.t(),
            parent: handle() | :root,
            status: atom(),
            usage: Yach.Usage.session_total()
          }
        ]
  def roster(session_id), do: GenServer.call(team(session_id), {:roster, session_id})

  @doc """
  Blocks until the calling process holds one of the team's `generating`
  slots, which it keeps until it exits. Called by an agent's model request
  task, never by the session server, so the team can call sessions freely.
  """
  @spec acquire_slot(String.t()) :: :ok
  def acquire_slot(session_id),
    do: GenServer.call(team(session_id), {:acquire_slot, session_id}, :infinity)

  @doc """
  Cancels the turns of the caller's live descendants, which stay alive and
  idle. The caller gets its children's `:cancelled` results; deeper
  descendants do not report to parents cancelled in the same cascade.
  Session servers cast to a running team directly instead, since this may
  start one.
  """
  @spec cancel_descendants(String.t()) :: :ok
  def cancel_descendants(session_id),
    do: GenServer.cast(team(session_id), {:cancel_descendants, session_id})

  defp team(session_id) do
    {:ok, session} = Store.fetch_session(session_id)
    Yach.Teams.ensure(session.team_id)
  end
end
