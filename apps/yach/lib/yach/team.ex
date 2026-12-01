defmodule Yach.Team do
  @moduledoc """
  Public API for a session's team of agents.

  The caller is identified by its session id; its team is the one named by
  the session's `team_id`, whose `Yach.Team.Server` is started on first use.
  `wait` and `stop` only see the caller's descendants, while `roster` lists
  the whole team and `send` and `post` reach any running member.
  """
  import Kernel, except: [spawn: 3, send: 2]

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
  Waits up to `timeout_ms` for the first of `handles` to finish its task,
  or returns at once when one already reported. Every listed agent gets an
  entry: its result, or `{:running, handle}` while it still works. A result
  taken by a waiter is not sent to the parent, so the results of agents
  still running later reach the parent as usual. A result a waiter or the
  parent already received reads only `[already delivered]`. A result without
  a final message reads `(no final message; turn ended: <outcome>)`.
  """
  @spec wait(String.t(), [handle()], pos_integer()) ::
          {:ok, [result() | {:running, handle()}]} | {:error, String.t()}
  def wait(session_id, handles, timeout_ms),
    do: GenServer.call(team(session_id), {:wait, session_id, handles, timeout_ms}, :infinity)

  @doc """
  The session id of the caller's descendant `handle`, finished or still
  running. Refuses unknown handles and non-descendants.
  """
  @spec member_session(String.t(), handle()) :: {:ok, String.t()} | {:error, String.t()}
  def member_session(session_id, handle),
    do: GenServer.call(team(session_id), {:member_session, session_id, handle})

  @doc "Stops `handle` and its descendants, deepest first."
  @spec stop(String.t(), handle()) :: :ok | {:error, :unknown}
  def stop(session_id, handle),
    do: GenServer.call(team(session_id), {:stop, session_id, handle}, :infinity)

  @doc """
  The whole team, excluding the root, in spawn order, with their `Yach.Usage.totals/1`
  and their agent's `#rrggbb` color or nil.
  `status` is the session status, or `:waiting_slot` while its model request
  waits for a generation slot and `:asking` while it has a dialog open.
  """
  @spec roster(String.t()) :: [
          %{
            handle: handle(),
            session_id: String.t(),
            agent: String.t(),
            color: String.t() | nil,
            parent: handle() | :root,
            status: atom(),
            usage: Yach.Usage.session_total()
          }
        ]
  def roster(session_id), do: GenServer.call(team(session_id), {:roster, session_id})

  @doc """
  Sends `text` to the teammate `to`, `"root"` or the caller's `:parent`,
  waking it when idle. A message from a parent to its own child is a
  follow-up: the child's next result reports back like a task's. Fails with
  a readable reason, starting with `"loop guard: "` when the message would
  exceed the team's `max_hops` or the caller's `sends_per_turn`.
  """
  @spec send(String.t(), handle() | :parent, String.t()) :: :ok | {:error, String.t()}
  def send(session_id, to, text),
    do: GenServer.call(team(session_id), {:send, session_id, to, text}, :infinity)

  @doc """
  Posts `text` to every other running member without waking anyone; each
  sees it at its next model request. A post counts as one send. With
  `as: :operator` it comes from `"operator"`, reaches every running member
  including the root and is not subject to the loop guards.
  """
  @spec post(String.t(), String.t(), as: :operator) :: :ok | {:error, String.t()}
  def post(session_id, text, opts \\ []),
    do: GenServer.call(team(session_id), {:post, session_id, text, opts[:as]}, :infinity)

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

  @doc "The team limits, from the `team.*` settings."
  @spec limits() :: %{
          depth: pos_integer(),
          live: pos_integer(),
          generating: pos_integer(),
          max_hops: pos_integer(),
          sends_per_turn: pos_integer(),
          budget_warning: float(),
          idle_timeout: pos_integer()
        }
  def limits do
    for key <- ~w(depth live generating max_hops sends_per_turn budget_warning idle_timeout)a,
        into: %{},
        do: {key, Yach.Settings.get("team.#{key}")}
  end

  defp team(session_id) do
    {:ok, session} = Store.fetch_session(session_id)
    Yach.Teams.ensure(session.team_id)
  end
end
