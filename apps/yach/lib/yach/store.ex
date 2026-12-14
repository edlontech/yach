defmodule Yach.Store do
  @moduledoc "SQLite-backed session and message tree operations."
  import Ecto.Query

  alias Yach.Repo
  alias Yach.Store.McpCatalog
  alias Yach.Store.Message
  alias Yach.Store.PanelGrant
  alias Yach.Store.PanelStructure
  alias Yach.Store.PluginInstall
  alias Yach.Store.Session
  alias Yach.Store.SessionPanel
  alias Yach.Store.TrustedProject

  @doc "Inserts a session row."
  @spec insert_session(map()) :: {:ok, Session.t()} | {:error, Ecto.Changeset.t()}
  def insert_session(attrs), do: %Session{} |> Session.changeset(attrs) |> Repo.insert()

  @doc "Fetches a session row."
  @spec fetch_session(String.t()) :: {:ok, Session.t()} | :error
  def fetch_session(id) do
    case Repo.get(Session, id) do
      nil -> :error
      session -> {:ok, session}
    end
  end

  @doc "Applies `attrs` to a session row."
  @spec update_session(Session.t(), map()) :: {:ok, Session.t()} | {:error, Ecto.Changeset.t()}
  def update_session(session, attrs), do: session |> Session.changeset(attrs) |> Repo.update()

  @doc "Lists every session row, most recently updated first."
  @spec list_sessions() :: [Session.t()]
  def list_sessions, do: Repo.all(from s in Session, order_by: [desc: s.updated_at])

  @doc "The most recently updated root session, if any."
  @spec last_root_session() :: Session.t() | nil
  def last_root_session do
    Repo.one(
      from s in Session,
        where: is_nil(s.parent_session_id),
        order_by: [desc: s.updated_at],
        limit: 1
    )
  end

  @doc "Lists team sessions in insertion order."
  @spec list_team(String.t()) :: [Session.t()]
  def list_team(team_id) do
    Repo.all(from s in Session, where: s.team_id == ^team_id, order_by: s.inserted_at)
  end

  @doc """
  Inserts a message and makes it the session's head in the same transaction.

  `pending:` also replaces the session's pending state in that transaction.
  Returns `{:error, :session_not_found}` when the session row does not exist.
  """
  @spec insert_message(map(), keyword()) :: {:ok, Message.t()} | {:error, term()}
  def insert_message(attrs, opts \\ []) do
    attrs = Map.put(attrs, :id, Ecto.UUID.generate())

    set =
      Keyword.take(opts, [:pending]) ++
        [head_message_id: attrs.id, updated_at: DateTime.utc_now()]

    Repo.transaction(fn ->
      {count, _} = Repo.update_all(from(s in Session, where: s.id == ^attrs.session_id), set: set)

      if count == 0, do: Repo.rollback(:session_not_found)

      case %Message{} |> Message.changeset(attrs) |> Repo.insert() do
        {:ok, row} -> row
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc "Stores the initial memory index without changing session recency, even when empty."
  @spec put_memory_prompt(Session.t(), String.t()) :: Session.t()
  def put_memory_prompt(session, prompt) do
    {1, _} =
      Repo.update_all(from(s in Session, where: s.id == ^session.id),
        set: [memory_prompt: prompt]
      )

    %{session | memory_prompt: prompt}
  end

  @doc "Replaces a session's pending state: held notices and queued prompts."
  @spec put_pending(String.t(), map()) :: :ok
  def put_pending(session_id, pending) do
    Repo.update_all(from(s in Session, where: s.id == ^session_id), set: [pending: pending])
    :ok
  end

  @doc "Fetches a message row."
  @spec fetch_message(String.t()) :: {:ok, Message.t()} | :error
  def fetch_message(id) do
    case Repo.get(Message, id) do
      nil -> :error
      message -> {:ok, message}
    end
  end

  @doc "Whether project root `root` is trusted."
  @spec trusted?(String.t()) :: boolean()
  def trusted?(root), do: Repo.exists?(from t in TrustedProject, where: t.root == ^root)

  @doc "Marks project root `root` as trusted; trusting twice is a no-op."
  @spec trust(String.t()) :: :ok | {:error, Ecto.Changeset.t()}
  def trust(root) do
    %TrustedProject{root: root, trusted_at: DateTime.utc_now()}
    |> Repo.insert(on_conflict: :nothing)
    |> case do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  @doc "Removes `root` from the trusted projects."
  @spec untrust(String.t()) :: :ok
  def untrust(root) do
    Repo.delete_all(from t in TrustedProject, where: t.root == ^root)
    :ok
  end

  @doc "Inserts or replaces the install row of one plugin in one scope."
  @spec upsert_plugin_install(map()) :: {:ok, PluginInstall.t()} | {:error, Ecto.Changeset.t()}
  def upsert_plugin_install(attrs) do
    %PluginInstall{}
    |> PluginInstall.changeset(attrs)
    |> Repo.insert(
      on_conflict: {:replace_all_except, [:scope_key, :plugin_id]},
      conflict_target: [:scope_key, :plugin_id]
    )
  end

  @doc "Lists the plugin installs of `scope_keys`."
  @spec list_plugin_installs([String.t()]) :: [PluginInstall.t()]
  def list_plugin_installs(scope_keys) do
    Repo.all(
      from i in PluginInstall,
        where: i.scope_key in ^scope_keys,
        order_by: [i.scope_key, i.plugin_id]
    )
  end

  @doc "Drops the install row of one plugin in one scope."
  @spec delete_plugin_install(String.t(), String.t()) :: :ok
  def delete_plugin_install(scope_key, plugin_id) do
    Repo.delete_all(
      from i in PluginInstall, where: i.scope_key == ^scope_key and i.plugin_id == ^plugin_id
    )

    :ok
  end

  @doc "The artifact digests that install rows of any scope refer to."
  @spec plugin_artifact_digests() :: [String.t()]
  def plugin_artifact_digests,
    do: Repo.all(from i in PluginInstall, distinct: true, select: i.artifact_digest)

  @doc "Inserts or replaces one panel structure in one scope."
  @spec upsert_panel_structure(map()) :: {:ok, PanelStructure.t()} | {:error, Ecto.Changeset.t()}
  def upsert_panel_structure(attrs) do
    %PanelStructure{}
    |> PanelStructure.changeset(attrs)
    |> Repo.insert(
      on_conflict: {:replace_all_except, [:scope_key, :name]},
      conflict_target: [:scope_key, :name]
    )
  end

  @doc "Lists the panel structures of `scope_keys`."
  @spec list_panel_structures([String.t()]) :: [PanelStructure.t()]
  def list_panel_structures(scope_keys) do
    Repo.all(
      from s in PanelStructure, where: s.scope_key in ^scope_keys, order_by: [s.scope_key, s.name]
    )
  end

  @doc "Removes the panel structure with the exact scope and name, if present."
  @spec delete_panel_structure(String.t(), String.t()) :: :ok | :error
  def delete_panel_structure(scope_key, name) do
    case Repo.delete_all(
           from s in PanelStructure, where: s.scope_key == ^scope_key and s.name == ^name
         ) do
      {0, _} -> :error
      {1, _} -> :ok
    end
  end

  @doc "Records approval for a panel call; approving it again is a no-op."
  @spec put_panel_grant(String.t(), String.t(), String.t()) :: :ok
  def put_panel_grant(project_key, name, digest) do
    %PanelGrant{}
    |> PanelGrant.changeset(%{project_key: project_key, name: name, digest: digest})
    |> Repo.insert!(on_conflict: :nothing, conflict_target: [:project_key, :name, :digest])

    :ok
  end

  @doc "Whether the exact panel call has been approved in the project."
  @spec panel_grant?(String.t(), String.t(), String.t()) :: boolean()
  def panel_grant?(project_key, name, digest) do
    Repo.exists?(
      from g in PanelGrant,
        where: g.project_key == ^project_key and g.name == ^name and g.digest == ^digest
    )
  end

  @doc "Removes grants for `name` outside the kept digests in the selected projects."
  @spec prune_panel_grants([String.t()] | :all, String.t(), [String.t()]) :: :ok
  def prune_panel_grants(project_keys, name, kept) do
    query = from g in PanelGrant, where: g.name == ^name and g.digest not in ^kept

    query =
      if project_keys == :all, do: query, else: where(query, [g], g.project_key in ^project_keys)

    Repo.delete_all(query)
    :ok
  end

  @doc "The panels active in root session `session_id`, in strip order."
  @spec list_session_panels(String.t()) :: [SessionPanel.t()]
  def list_session_panels(session_id) do
    Repo.all(from p in SessionPanel, where: p.session_id == ^session_id, order_by: p.position)
  end

  @doc "Inserts or replaces one active panel of a root session."
  @spec upsert_session_panel(map()) :: {:ok, SessionPanel.t()} | {:error, Ecto.Changeset.t()}
  def upsert_session_panel(attrs) do
    %SessionPanel{}
    |> SessionPanel.changeset(attrs)
    |> Repo.insert(
      on_conflict: {:replace_all_except, [:session_id, :name]},
      conflict_target: [:session_id, :name]
    )
  end

  @doc "Removes panel `name` from root session `session_id`, if present."
  @spec delete_session_panel(String.t(), String.t()) :: :ok
  def delete_session_panel(session_id, name) do
    Repo.delete_all(
      from p in SessionPanel, where: p.session_id == ^session_id and p.name == ^name
    )

    :ok
  end

  @doc "Inserts or replaces the cached catalog of one MCP server in one scope."
  @spec upsert_mcp_catalog(map()) :: {:ok, McpCatalog.t()} | {:error, Ecto.Changeset.t()}
  def upsert_mcp_catalog(attrs) do
    %McpCatalog{}
    |> McpCatalog.changeset(attrs)
    |> Repo.insert(
      on_conflict: {:replace_all_except, [:scope_key, :server_id]},
      conflict_target: [:scope_key, :server_id]
    )
  end

  @doc "Lists the cached MCP catalogs of `scope_keys`."
  @spec list_mcp_catalogs([String.t()]) :: [McpCatalog.t()]
  def list_mcp_catalogs(scope_keys) do
    Repo.all(
      from c in McpCatalog,
        where: c.scope_key in ^scope_keys,
        order_by: [c.scope_key, c.server_id]
    )
  end

  @doc "Drops the cached catalog of one MCP server in one scope."
  @spec delete_mcp_catalog(String.t(), String.t()) :: :ok
  def delete_mcp_catalog(scope_key, server_id) do
    Repo.delete_all(
      from c in McpCatalog, where: c.scope_key == ^scope_key and c.server_id == ^server_id
    )

    :ok
  end

  @doc "Disabled MCP tools in `scope_keys` as `{scope_key, server_id, tool_name}`."
  @spec list_mcp_disabled_tools([String.t()]) :: [{String.t(), String.t(), String.t()}]
  def list_mcp_disabled_tools(scope_keys) do
    Repo.all(
      from t in "mcp_disabled_tools",
        where: t.scope_key in ^scope_keys,
        select: {t.scope_key, t.server_id, t.tool_name}
    )
  end

  @doc "Records whether an MCP tool is enabled; only disabled tools are stored."
  @spec set_mcp_tool_enabled(String.t(), String.t(), String.t(), boolean()) :: :ok
  def set_mcp_tool_enabled(scope_key, server_id, tool_name, true) do
    Repo.delete_all(
      from t in "mcp_disabled_tools",
        where:
          t.scope_key == ^scope_key and t.server_id == ^server_id and
            t.tool_name == ^tool_name
    )

    :ok
  end

  def set_mcp_tool_enabled(scope_key, server_id, tool_name, false) do
    Repo.insert_all(
      "mcp_disabled_tools",
      [%{scope_key: scope_key, server_id: server_id, tool_name: tool_name}],
      on_conflict: :nothing
    )

    :ok
  end

  @doc "Disabled MCP servers in `scope_keys` as `{scope_key, server_id}`."
  @spec list_mcp_disabled_servers([String.t()]) :: [{String.t(), String.t()}]
  def list_mcp_disabled_servers(scope_keys) do
    Repo.all(
      from s in "mcp_disabled_servers",
        where: s.scope_key in ^scope_keys,
        select: {s.scope_key, s.server_id}
    )
  end

  @doc "Records whether an MCP server is enabled; only disabled servers are stored."
  @spec set_mcp_server_enabled(String.t(), String.t(), boolean()) :: :ok
  def set_mcp_server_enabled(scope_key, server_id, true) do
    Repo.delete_all(
      from s in "mcp_disabled_servers",
        where: s.scope_key == ^scope_key and s.server_id == ^server_id
    )

    :ok
  end

  def set_mcp_server_enabled(scope_key, server_id, false) do
    Repo.insert_all(
      "mcp_disabled_servers",
      [%{scope_key: scope_key, server_id: server_id}],
      on_conflict: :nothing
    )

    :ok
  end

  @doc "MCP lifecycle overrides in `scope_keys` as `{scope_key, server_id, lifecycle}`."
  @spec list_mcp_server_lifecycles([String.t()]) ::
          [{String.t(), String.t(), :lazy | :keep_alive}]
  def list_mcp_server_lifecycles(scope_keys) do
    Repo.all(
      from s in "mcp_server_lifecycles",
        where: s.scope_key in ^scope_keys,
        select: {s.scope_key, s.server_id, s.lifecycle}
    )
    |> Enum.map(fn {key, id, lifecycle} -> {key, id, String.to_existing_atom(lifecycle)} end)
  end

  @doc "Records the lifecycle chosen for an MCP server, overriding its config."
  @spec set_mcp_server_lifecycle(String.t(), String.t(), :lazy | :keep_alive) :: :ok
  def set_mcp_server_lifecycle(scope_key, server_id, lifecycle)
      when lifecycle in [:lazy, :keep_alive] do
    Repo.insert_all(
      "mcp_server_lifecycles",
      [%{scope_key: scope_key, server_id: server_id, lifecycle: Atom.to_string(lifecycle)}],
      on_conflict: {:replace, [:lifecycle]},
      conflict_target: [:scope_key, :server_id]
    )

    :ok
  end

  @doc "Stopped plugins in `scope_keys` as `{scope_key, plugin_id}`."
  @spec list_disabled_plugins([String.t()]) :: [{String.t(), String.t()}]
  def list_disabled_plugins(scope_keys) do
    Repo.all(
      from p in "disabled_plugins",
        where: p.scope_key in ^scope_keys,
        select: {p.scope_key, p.plugin_id}
    )
  end

  @doc "Records whether a plugin is enabled; only stopped plugins are stored."
  @spec set_plugin_enabled(String.t(), String.t(), boolean()) :: :ok
  def set_plugin_enabled(scope_key, plugin_id, true) do
    Repo.delete_all(
      from p in "disabled_plugins",
        where: p.scope_key == ^scope_key and p.plugin_id == ^plugin_id
    )

    :ok
  end

  def set_plugin_enabled(scope_key, plugin_id, false) do
    Repo.insert_all(
      "disabled_plugins",
      [%{scope_key: scope_key, plugin_id: plugin_id}],
      on_conflict: :nothing
    )

    :ok
  end

  @doc "Blacklisted skill names."
  @spec list_disabled_skills() :: [String.t()]
  def list_disabled_skills, do: Repo.all(from(s in "disabled_skills", select: s.name))

  @doc "Records whether a skill is enabled; only disabled skills are stored."
  @spec set_skill_enabled(String.t(), boolean()) :: :ok
  def set_skill_enabled(name, true) do
    Repo.delete_all(from s in "disabled_skills", where: s.name == ^name)
    :ok
  end

  def set_skill_enabled(name, false) do
    Repo.insert_all("disabled_skills", [%{name: name}], on_conflict: :nothing)
    :ok
  end

  @typedoc "A skill's load counts by source and the time of its latest load."
  @type skill_load_stats :: %{
          model: non_neg_integer(),
          user: non_neg_integer(),
          last_at: DateTime.t()
        }

  @doc "Stores one skill load; `source` is `model` or `user`."
  @spec insert_skill_load(%{
          name: String.t(),
          source: String.t(),
          session_id: String.t() | nil,
          cwd: Path.t()
        }) :: :ok
  def insert_skill_load(load) do
    Repo.insert_all("skill_loads", [Map.put(load, :inserted_at, DateTime.utc_now())])
    :ok
  end

  @doc "Load counts and latest load time of every skill loaded at least once, by name."
  @spec skill_load_stats() :: %{String.t() => skill_load_stats()}
  def skill_load_stats do
    from(l in "skill_loads",
      group_by: l.name,
      select:
        {l.name, sum(fragment("? = 'model'", l.source)), sum(fragment("? = 'user'", l.source)),
         type(max(l.inserted_at), :utc_datetime_usec)}
    )
    |> Repo.all()
    |> Map.new(fn {name, model, user, last_at} ->
      {name, %{model: model, user: user, last_at: last_at}}
    end)
  end
end
