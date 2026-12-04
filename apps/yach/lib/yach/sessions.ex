defmodule Yach.Sessions do
  @moduledoc "Starts, resumes, forks and stops persistent sessions on this node."
  use DynamicSupervisor

  alias Yach.Error.Invalid.MessageNotFound
  alias Yach.Error.Invalid.SessionNotFound
  alias Yach.Permissions.Mode
  alias Yach.Session.History
  alias Yach.Session.Registry
  alias Yach.Store

  @placeholder_model "openai:gpt-5"

  @doc "Starts the dynamic supervisor that owns every session."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts), do: DynamicSupervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts), do: DynamicSupervisor.init(strategy: :one_for_one)

  @doc """
  Persists a new session from `opts` and starts it.

  `:model`, `:mode`, `:effort`, `:cwd` and `:system_prompt` are optional. A
  key left out (an explicit `nil` effort counts as given) comes from its
  `defaults.*` setting, then the most recently used root session, then the
  first available model, `Yach.Permissions.Mode.default/0` and no effort.
  Returns the new session id.
  """
  @spec start(keyword()) :: {:ok, String.t()} | {:error, term()}
  def start(opts) do
    id = Ecto.UUID.generate()
    opts = with_defaults(opts)

    with {:ok, session} <-
           Store.insert_session(%{
             id: id,
             root_session_id: id,
             team_id: id,
             model: Keyword.fetch!(opts, :model),
             permission_mode: Atom.to_string(Keyword.fetch!(opts, :mode)),
             reasoning_effort: opts[:effort] && Atom.to_string(opts[:effort]),
             cwd: Keyword.get(opts, :cwd) || File.cwd!(),
             system_prompt: Keyword.get(opts, :system_prompt)
           }) do
      start_child(session, opts)
    end
  end

  defp with_defaults(opts) do
    last =
      if Enum.all?([:model, :mode, :effort], &Keyword.has_key?(opts, &1)),
        do: nil,
        else: Store.last_root_session()

    opts
    |> Keyword.put_new_lazy(:model, fn -> default_model(last) end)
    |> Keyword.put_new_lazy(:mode, fn -> default_mode(last) end)
    |> Keyword.put_new_lazy(:effort, fn -> default_effort(last) end)
  end

  defp default_model(last) do
    Yach.Settings.get("defaults.model") || last_value(last, :model) || first_available() ||
      @placeholder_model
  end

  defp default_mode(last) do
    case Mode.parse(Yach.Settings.get("defaults.mode") || last_value(last, :permission_mode)) do
      {:ok, mode} -> mode
      :error -> Mode.default()
    end
  end

  defp default_effort(last) do
    Yach.Session.parse_effort(
      Yach.Settings.get("defaults.effort") || last_value(last, :reasoning_effort)
    )
  end

  defp last_value(nil, _field), do: nil
  defp last_value(session, field), do: Map.fetch!(session, field)

  defp first_available, do: Yach.Models.available() |> List.first() |> then(&(&1 && &1.spec))

  @doc "Returns the id of running session `id`, starting it from the store if needed."
  @spec resume(String.t()) :: {:ok, String.t()} | {:error, SessionNotFound.t()}
  def resume(id) do
    if Registry.whereis({:server, id}) do
      {:ok, id}
    else
      with {:ok, session} <- find_session(id), do: start_child(session, [])
    end
  end

  @doc """
  Starts a new session branched from message `message_id` of session `id`.

  The message must belong to the same root session; the fork becomes a root
  session of its own team.
  """
  @spec fork(String.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def fork(id, message_id) do
    fork_id = Ecto.UUID.generate()

    with {:ok, session} <- find_session(id),
         {:ok, message} <- find_message(message_id),
         {:ok, owner} <- Store.fetch_session(message.session_id),
         true <- owner.root_session_id == session.root_session_id,
         {:ok, fork} <-
           Store.insert_session(%{
             id: fork_id,
             root_session_id: session.root_session_id,
             team_id: fork_id,
             model: session.model,
             permission_mode: session.permission_mode,
             reasoning_effort: session.reasoning_effort,
             system_prompt: session.system_prompt,
             cwd: session.cwd,
             head_message_id: message_id
           }) do
      start_child(fork, [])
    else
      bad when bad in [false, :error] -> {:error, %MessageNotFound{message_id: message_id}}
      error -> error
    end
  end

  @doc """
  Creates and starts a child session running `agent` under `parent`, in the
  parent's team, lineage and `cwd`.

  The agent's body is the system prompt; its `model` and `effort` default to
  the parent's, and a nil `mode` stores a nil `permission_mode` (inherit).
  Built-in General Purpose uses the team's root model and effort instead,
  while inheriting the caller's tool and subagent permissions.
  The rest of the definition is snapshotted in `agent_config` with string
  keys. `:fresh` starts with an empty history; `:fork` starts at the parent's
  head, or just before the earliest assistant message in the parent's chain
  whose tool calls are still unanswered (such as the in-flight spawn call,
  possibly with some results already saved), so the child never repairs them
  as orphans. `parent` must be its current row, since its head is the fork point.
  """
  @spec start_agent(%{
          parent: Store.Session.t(),
          agent: Yach.Agent.t(),
          handle: String.t(),
          context: :fresh | :fork
        }) :: {:ok, String.t()} | {:error, term()}
  def start_agent(%{
        parent: %Store.Session{team_id: team_id} = parent,
        agent: %Yach.Agent{} = agent,
        handle: handle,
        context: context
      })
      when is_binary(team_id) do
    settings = inherited_settings(agent, parent)

    with {:ok, session} <-
           Store.insert_session(%{
             id: Ecto.UUID.generate(),
             root_session_id: parent.root_session_id,
             team_id: team_id,
             parent_session_id: parent.id,
             agent: agent.name,
             handle: handle,
             agent_config: agent_config(agent, parent),
             model: agent.model || settings.model,
             permission_mode: agent.mode && Atom.to_string(agent.mode),
             reasoning_effort:
               if(agent.effort, do: Atom.to_string(agent.effort), else: settings.reasoning_effort),
             system_prompt: agent.body,
             cwd: parent.cwd,
             head_message_id: agent_head(parent, context)
           }) do
      start_child(session, [])
    end
  end

  @doc "Stops session `id` and its children; a missing session is a no-op."
  @spec stop(String.t()) :: :ok
  def stop(id) do
    case Registry.whereis({:supervisor, id}) do
      nil -> :ok
      pid -> DynamicSupervisor.terminate_child(__MODULE__, pid)
    end
  end

  @doc """
  Lists the persisted root sessions, most recently updated first, each with
  the `first_prompt` the user typed in it (nil before the first one).

  `cwd: path` keeps only the sessions started in that directory.
  """
  @spec list(keyword()) :: [map()]
  def list(opts \\ []) do
    cwd = opts[:cwd]

    Store.list_sessions()
    |> Enum.filter(&(is_nil(&1.parent_session_id) and (is_nil(cwd) or &1.cwd == cwd)))
    |> Enum.map(fn session ->
      session
      |> Map.take([
        :id,
        :root_session_id,
        :team_id,
        :model,
        :permission_mode,
        :reasoning_effort,
        :cwd,
        :updated_at
      ])
      |> Map.put(:first_prompt, History.first_prompt(session.head_message_id))
    end)
  end

  defp inherited_settings(%Yach.Agent{scope: :builtin, name: "general-purpose"}, parent) do
    {:ok, root} = Store.fetch_session(parent.team_id)
    root
  end

  defp inherited_settings(_agent, parent), do: parent

  defp agent_config(%Yach.Agent{scope: :builtin, name: "general-purpose"} = agent, parent) do
    permissions =
      case parent.agent_config do
        nil -> %{"allowed_subagents" => Enum.map(Yach.Agents.list(parent.cwd), & &1.name)}
        config -> Map.take(config, ["tools", "allowed_subagents"])
      end

    Map.merge(agent_config(agent), permissions)
  end

  defp agent_config(agent, _parent), do: agent_config(agent)

  defp agent_config(agent) do
    %{
      "max_turns" => agent.max_turns,
      "tools" => agent.tools,
      "allowed_subagents" => agent.allowed_subagents,
      "budget_warning" => agent.budget_warning,
      "idle_timeout" => agent.idle_timeout,
      "isolation" => Atom.to_string(agent.isolation),
      "color" => agent.color
    }
  end

  defp agent_head(_parent, :fresh), do: nil
  defp agent_head(%{head_message_id: nil}, :fork), do: nil

  defp agent_head(%{head_message_id: head_id}, :fork) do
    chain = History.load(head_id)
    open = chain |> History.orphaned_tool_calls() |> MapSet.new(& &1.id)

    case Enum.find(chain, &holds_any?(&1, open)) do
      nil -> head_id
      batch -> batch.parent_id
    end
  end

  defp holds_any?(%{message: %{role: :assistant, tool_calls: [_ | _] = calls}}, ids),
    do: Enum.any?(calls, &MapSet.member?(ids, &1.id))

  defp holds_any?(_row, _ids), do: false

  defp find_session(id) do
    case Store.fetch_session(id) do
      {:ok, session} -> {:ok, session}
      :error -> {:error, %SessionNotFound{session_id: id}}
    end
  end

  defp find_message(id) do
    case Store.fetch_message(id) do
      {:ok, message} -> {:ok, message}
      :error -> {:error, %MessageNotFound{message_id: id}}
    end
  end

  defp start_child(session, opts) do
    case DynamicSupervisor.start_child(
           __MODULE__,
           {Yach.Session.Supervisor,
            [session: session] ++
              Keyword.take(opts, [
                :tool_timeout,
                :command_timeout,
                :job_timeout,
                :panel_interval_ms
              ])}
         ) do
      {:ok, _pid} -> {:ok, session.id}
      {:error, {:already_started, _pid}} -> {:ok, session.id}
      error -> error
    end
  end
end
