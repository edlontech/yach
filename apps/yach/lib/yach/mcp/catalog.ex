defmodule Yach.MCP.Catalog do
  @moduledoc """
  Tracks declared MCP servers per scope, their cached tool catalogs and
  the registry entries that make them callable.

  `reload/1` reads the global config (`<home>/.yach/mcp.exs`,
  `<home>/.config/mcp/mcp.json`) and, when `cwd` is trusted, the project config
  (`<cwd>/.yach/mcp.exs`, `<cwd>/.mcp.json`) plus the cached catalog rows in the
  caller, then diffs declarations by digest. Every declared server gets a
  `Yach.MCP.Server` owner. A server whose cached row matches its digest is
  usable at once; one without is probed in a background task (five at a
  time) that starts it, lets the owner report its catalog through
  `put_catalog/5`, and stops it again unless it is `:keep_alive`. Reload never
  waits on a server.

  When a declaration changes, the catalog read under the old digest stays
  searchable and describable as a stale catalog until the new one arrives.
  It never resolves entries, confirmation policy or direct tools.

  This process registers the `mcp` proxy entry for every scope with at least
  one server, and each provider-legal `direct_tools` entry that no built-in or
  plugin tool already uses, so they vanish when it stops. Owners only ever
  cast to the catalog, which keeps the catalog free to call them. Changes are
  published on `topic/0` as `{:mcp, :changed}`.

  Servers and tools disabled through `set_server_enabled/3` and
  `set_tool_enabled/4` are stored per scope and survive reconnects and config
  changes. They are read from storage only when a scope is first created;
  after that this process's state is authoritative, so a reload cannot undo a
  toggle made while it ran. A disabled server keeps its declaration and cached catalog but is
  stopped, never probed or kept alive, and none of its tools resolve.

  A lifecycle chosen through `set_server_lifecycle/3` is stored the same way
  and overrides the declared `lifecycle` for as long as the server is declared.

  Each server row reports `auth`: nil for servers that do not use OAuth (stdio,
  or a static `authorization` header), otherwise whether `Yach.MCP.OAuth` holds
  a sign-in for the server's resource. `auth_target/2` resolves a server's
  sign-in target, and `restart_resource/1` restarts every owner of a resource
  after a sign-in or sign-out.

  Storage is best effort: the SQLite cache only saves probes and the trust
  lookup only refines collision checks, so a failure there is logged and
  never takes the catalog, and with it every MCP owner, down.
  """
  use GenServer

  require Logger

  alias Yach.MCP.Config
  alias Yach.MCP.OAuth
  alias Yach.MCP.Server
  alias Yach.ProjectTrust
  alias Yach.Store
  alias Yach.Tool.Entry

  @global "global"
  @provider_name ~r/^[a-zA-Z0-9_-]{1,64}$/
  @max_probes 5

  @type scope_key :: String.t()
  @type server_row :: %{
          id: String.t(),
          scope: :global | :project,
          status: Server.status(),
          reason: String.t() | nil,
          enabled: boolean(),
          listed: boolean(),
          tool_count: non_neg_integer(),
          disabled_count: non_neg_integer(),
          lifecycle: :lazy | :keep_alive,
          warnings: [String.t()],
          auth: nil | :signed_in | :signed_out
        }
  @type tool_row :: %{name: String.t(), description: String.t(), enabled: boolean()}

  @doc "Starts the MCP catalog, registered under `:name` or its module name."
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Reloads the global and, when trusted, the project MCP config for `cwd`."
  @spec reload(Path.t()) :: :ok | {:error, term()}
  def reload(cwd) do
    with home when is_binary(home) <- call(:home, {:error, :catalog_unavailable}) do
      project_key = ProjectTrust.scope_key(cwd)
      scopes = [{@global, nil, Config.load(home, ".config/mcp/mcp.json", [])}]

      scopes =
        if ProjectTrust.trusted?(cwd),
          do: scopes ++ [{project_key, cwd, Config.load(cwd, ".mcp.json", [])}],
          else: scopes

      keys = Enum.map(scopes, &elem(&1, 0))
      rows = Store.list_mcp_catalogs(keys)
      call({:apply, project_key, scopes, rows}, {:error, :catalog_unavailable})
    end
  end

  @doc """
  The config warnings and errors of the scopes visible from `scope_keys`,
  including entries that were skipped and so have no server row.
  """
  @spec config_warnings([scope_key()]) :: [String.t()]
  def config_warnings(scope_keys), do: call({:config_warnings, scope_keys}, [])

  @doc "The PubSub topic carrying `{:mcp, :changed}`."
  @spec topic() :: String.t()
  def topic, do: "mcp"

  @doc """
  One row per server visible from `scope_keys`, project servers first.
  `listed` is false while the server has neither a current nor a stale catalog.
  """
  @spec servers([scope_key()]) :: [server_row()]
  def servers(scope_keys) do
    for row <- call({:servers, scope_keys}, []) do
      status = owner_status(row.key, row.id)
      auth = row.resource && if(OAuth.signed_in?(row.resource), do: :signed_in, else: :signed_out)

      row
      |> Map.drop([:key, :resource])
      |> Map.merge(%{status: status.status, reason: status.reason, auth: auth})
    end
  end

  @doc """
  The OAuth sign-in target of server `server_id` as visible from `cwd` (a
  project declaration shadows a global one), with its client settings
  resolved.
  """
  @spec auth_target(Path.t(), String.t()) :: {:ok, OAuth.target()} | {:error, String.t()}
  def auth_target(cwd, server_id),
    do:
      call(
        {:auth_target, ProjectTrust.scope_keys(cwd), server_id},
        {:error, "MCP catalog unavailable"}
      )

  @doc """
  Stops every enabled server whose declaration resolves to `resource` and
  probes it again, keeping cached catalogs. Called after a sign-in or sign-out.
  """
  @spec restart_resource(String.t()) :: :ok
  def restart_resource(resource), do: GenServer.cast(__MODULE__, {:restart_resource, resource})

  defp owner_status(key, id) do
    Server.status(Server.name(key, id))
  catch
    :exit, _reason -> %{status: :stopped, reason: nil}
  end

  @doc "The cached tools of one server visible from `scope_keys`, sorted by name."
  @spec tools([scope_key()], String.t()) :: [tool_row()]
  def tools(scope_keys, server_id), do: call({:tools, scope_keys, server_id}, [])

  @doc """
  Enables or disables a whole server visible from `cwd`. Disabling stops it;
  enabling probes it when no catalog is cached and starts it when
  `:keep_alive`. The choice persists across restarts.
  """
  @spec set_server_enabled(Path.t(), String.t(), boolean()) :: :ok | {:error, term()}
  def set_server_enabled(cwd, server_id, enabled?) do
    keys = ProjectTrust.scope_keys(cwd)
    call({:set_server_enabled, keys, server_id, enabled?}, {:error, :catalog_unavailable})
  end

  @doc """
  Sets the lifecycle of a server visible from `cwd`, overriding its config.
  `:keep_alive` starts an enabled server now and keeps it running; `:lazy`
  lets it stop after `idle_timeout`. The choice persists across restarts.
  """
  @spec set_server_lifecycle(Path.t(), String.t(), :lazy | :keep_alive) ::
          :ok | {:error, term()}
  def set_server_lifecycle(cwd, server_id, lifecycle) when lifecycle in [:lazy, :keep_alive] do
    keys = ProjectTrust.scope_keys(cwd)
    call({:set_server_lifecycle, keys, server_id, lifecycle}, {:error, :catalog_unavailable})
  end

  @doc """
  Enables or disables one tool of a server visible from `cwd`. A disabled tool
  is hidden from `search/2`, unresolvable through `entry/2` and never
  registered as a direct tool. The choice persists across restarts.
  """
  @spec set_tool_enabled(Path.t(), String.t(), String.t(), boolean()) :: :ok | {:error, term()}
  def set_tool_enabled(cwd, server_id, tool_name, enabled?) do
    keys = ProjectTrust.scope_keys(cwd)

    call(
      {:set_tool_enabled, keys, server_id, tool_name, enabled?},
      {:error, :catalog_unavailable}
    )
  end

  @doc """
  Enabled tools whose `"<server>__<tool> <description>"` matches `query`: every
  word as a case-insensitive substring, or a `/regex/`. An empty query lists all.
  """
  @spec search([scope_key()], String.t()) :: [
          %{name: String.t(), server: String.t(), summary: String.t()}
        ]
  def search(scope_keys, query), do: call({:search, scope_keys, query}, [])

  @doc "Returns the cached specification and annotations for `<server>__<tool>` visible from `scope_keys`, or `:error` when not found or unavailable."
  @spec describe([scope_key()], String.t()) ::
          {:ok, %{spec: Yach.Tool.specification(), annotations: map()}} | :error
  def describe(scope_keys, name), do: call({:describe, scope_keys, name}, :error)

  @doc """
  The entry for `<server>__<tool>`. A declared server whose catalog was never
  read resolves any tool name, so calls work while it is being probed.
  """
  @spec entry([scope_key()], String.t()) :: {:ok, Entry.t()} | :error
  def entry(scope_keys, name), do: call({:entry, scope_keys, name}, :error)

  @doc """
  The declaration of `server_id` in `scope_key` for a call to `tool`, refused
  when the server or that tool is disabled now, whatever the caller's snapshot.
  """
  @spec declaration(scope_key(), String.t(), String.t()) ::
          {:ok, Config.declaration()} | {:error, String.t()}
  def declaration(scope_key, server_id, tool),
    do: call({:declaration, scope_key, server_id, tool}, {:error, "catalog unavailable"})

  @doc """
  Whether running `name` from `cwd` needs confirmation, by the server's
  `confirm:` setting and the tool's annotations. A name without `__` is
  `:not_mcp` without any lookup; a `__` name fails closed to `:confirm`
  while the catalog is unavailable.
  """
  @spec policy(Path.t(), String.t()) :: :confirm | :pass | :not_mcp
  def policy(cwd, name) do
    if String.contains?(name, "__"),
      do: call({:policy, ProjectTrust.scope_keys(cwd), name}, :confirm),
      else: :not_mcp
  end

  @doc """
  Stores a server's freshly read catalog. Owners call this; it never blocks
  them. `digest` is the declaration the owner read it under; a catalog whose
  declaration has since changed is dropped.
  """
  @spec put_catalog(scope_key(), String.t(), [map()], map(), String.t()) :: :ok
  def put_catalog(scope_key, server_id, tools, server_info, digest),
    do:
      GenServer.cast(__MODULE__, {:put_catalog, scope_key, server_id, tools, server_info, digest})

  @doc """
  Stops one enabled server visible from `cwd` and probes it again to re-read
  its tools. Its cached catalog stays in use until the new one arrives.
  """
  @spec refresh(Path.t(), String.t()) :: :ok | {:error, term()}
  def refresh(cwd, server_id),
    do: call({:refresh, ProjectTrust.scope_keys(cwd), server_id}, {:error, :catalog_unavailable})

  @doc "Stops one server visible from `cwd`, drops its cached catalog and probes it again."
  @spec reconnect(Path.t(), String.t()) :: :ok | {:error, term()}
  def reconnect(cwd, server_id),
    do:
      call({:reconnect, ProjectTrust.scope_keys(cwd), server_id}, {:error, :catalog_unavailable})

  defp call(message, fallback) do
    GenServer.call(__MODULE__, message)
  catch
    :exit, _reason -> fallback
  end

  ## Server

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    {:ok, tasks} = Task.Supervisor.start_link()

    home =
      Keyword.get(opts, :home) || Application.get_env(:yach, :plugins_home) ||
        System.user_home!()

    {:ok, %{home: home, tasks: tasks, scopes: %{}, probe_queue: [], probing: 0}}
  end

  @impl true
  def handle_call(:home, _from, state), do: {:reply, state.home, state}

  def handle_call({:apply, project_key, loaded, rows}, _from, state) do
    state =
      if Enum.any?(loaded, &(elem(&1, 0) == project_key)) do
        state
      else
        apply_scope(state, project_key, nil, {:ok, %{declarations: [], warnings: []}}, [])
      end

    state =
      Enum.reduce(loaded, state, fn {key, root, result}, acc ->
        apply_scope(acc, key, root, result, Enum.filter(rows, &(&1.scope_key == key)))
      end)

    publish()
    {:reply, :ok, start_probes(state)}
  end

  def handle_call({:servers, keys}, _from, state) do
    rows =
      for {key, decl} <- visible(state, keys) do
        scope = state.scopes[key]

        %{
          key: key,
          id: decl.id,
          scope: if(key == @global, do: :global, else: :project),
          enabled: not server_disabled?(scope, decl.id),
          listed: search_tools(scope, decl.id) != nil,
          tool_count: length(cached_tools(scope, decl.id) || []),
          disabled_count: MapSet.size(disabled(scope, decl.id)),
          lifecycle: decl.lifecycle,
          warnings: warnings(scope, decl.id),
          resource: resource(decl)
        }
      end

    {:reply, rows, state}
  end

  def handle_call({:config_warnings, keys}, _from, state) do
    warnings =
      for key <- keys, scope = state.scopes[key], scope != nil, reduce: [] do
        acc ->
          error = if scope.config_error, do: ["config error: #{scope.config_error}"], else: []
          acc ++ error ++ scope.warnings
      end

    {:reply, warnings, state}
  end

  def handle_call({:tools, keys, id}, _from, state) do
    rows =
      case Enum.find(visible(state, keys), fn {_key, decl} -> decl.id == id end) do
        nil ->
          []

        {key, _decl} ->
          scope = state.scopes[key]

          for tool <- cached_tools(scope, id) || [] do
            %{
              name: tool["name"],
              description: summary(tool["description"] || ""),
              enabled: not MapSet.member?(disabled(scope, id), tool["name"])
            }
          end
      end

    {:reply, Enum.sort_by(rows, & &1.name), state}
  end

  def handle_call({:set_server_enabled, keys, id, enabled?}, _from, state) do
    case Enum.find(visible(state, keys), fn {_key, decl} -> decl.id == id end) do
      nil ->
        {:reply, {:error, "unknown server"}, state}

      {key, decl} ->
        persist(fn -> Store.set_mcp_server_enabled(key, id, enabled?) end)

        state = update_scope(state, key, &put_server_enabled(&1, id, enabled?))

        state = register_direct(state, key, id)

        state =
          if enabled? do
            activate(state, key, decl)
          else
            stop_client(key, id, :disabled)
            state
          end

        publish()
        {:reply, :ok, start_probes(state)}
    end
  end

  def handle_call({:set_server_lifecycle, keys, id, lifecycle}, _from, state) do
    case Enum.find(visible(state, keys), fn {_key, decl} -> decl.id == id end) do
      nil ->
        {:reply, {:error, "unknown server"}, state}

      {key, decl} ->
        persist(fn -> Store.set_mcp_server_lifecycle(key, id, lifecycle) end)
        decl = %{decl | lifecycle: lifecycle}

        state =
          update_scope(state, key, fn scope ->
            %{
              scope
              | lifecycles: Map.put(scope.lifecycles, id, lifecycle),
                declarations: Map.put(scope.declarations, id, decl)
            }
          end)

        set_owner_lifecycle(key, id, lifecycle)

        state =
          if lifecycle == :keep_alive and not server_disabled?(state.scopes[key], id),
            do: activate(state, key, decl),
            else: state

        publish()
        {:reply, :ok, start_probes(state)}
    end
  end

  def handle_call({:set_tool_enabled, keys, id, name, enabled?}, _from, state) do
    case Enum.find(visible(state, keys), fn {_key, decl} -> decl.id == id end) do
      nil ->
        {:reply, {:error, "unknown server"}, state}

      {key, _decl} ->
        persist(fn -> Store.set_mcp_tool_enabled(key, id, name, enabled?) end)

        state = update_scope(state, key, &put_tool_enabled(&1, id, name, enabled?))

        state = register_direct(state, key, id)
        publish()
        {:reply, :ok, state}
    end
  end

  def handle_call({:search, keys, query}, _from, state) do
    matches = matcher(String.trim(query))

    results =
      for {key, decl} <- visible(state, keys),
          tool <- search_tools(state.scopes[key], decl.id) || [],
          not disabled?(state.scopes[key], decl.id, tool["name"]),
          name = "#{decl.id}__#{tool["name"]}",
          description = tool["description"] || "",
          matches.("#{name} #{description}") do
        %{name: name, server: decl.id, summary: summary(description)}
      end

    {:reply, Enum.sort_by(results, & &1.name), state}
  end

  def handle_call({:describe, keys, name}, _from, state) do
    reply =
      case find_tool(state, keys, name) do
        {:ok, key, decl, tool} ->
          tool = stale_tool(state.scopes[key], decl.id, tool)

          {:ok,
           %{spec: tool_entry(key, decl.id, tool).spec, annotations: tool["annotations"] || %{}}}

        _other ->
          :error
      end

    {:reply, reply, state}
  end

  def handle_call({:entry, keys, name}, _from, state) do
    reply =
      case find_tool(state, keys, name) do
        {:ok, key, decl, tool} -> {:ok, tool_entry(key, decl.id, tool)}
        :error -> :error
      end

    {:reply, reply, state}
  end

  def handle_call({:declaration, key, id, tool}, _from, state) do
    scope = state.scopes[key]

    reply =
      cond do
        is_nil(get_in(state.scopes, [key, :declarations, id])) -> {:error, "unknown server"}
        server_disabled?(scope, id) -> {:error, "server is disabled"}
        disabled?(scope, id, tool) -> {:error, "tool is disabled"}
        true -> {:ok, scope.declarations[id]}
      end

    {:reply, reply, state}
  end

  def handle_call({:policy, keys, name}, _from, state) do
    reply =
      case find_tool(state, keys, name) do
        {:ok, _key, decl, tool} ->
          decide(decl.confirm, (is_map(tool) && tool["annotations"]) || %{})

        :error ->
          if(declared?(state, keys, name), do: decide(:destructive, %{}), else: :not_mcp)
      end

    {:reply, reply, state}
  end

  def handle_call({:reconnect, keys, id}, _from, state) do
    case Enum.find(visible(state, keys), fn {_key, decl} -> decl.id == id end) do
      nil ->
        {:reply, {:error, "unknown server"}, state}

      {key, decl} ->
        stop_client(key, id, :reconnect)
        persist(fn -> Store.delete_mcp_catalog(key, id) end)

        state =
          update_scope(
            state,
            key,
            &%{&1 | catalogs: Map.delete(&1.catalogs, id), stale: Map.delete(&1.stale, id)}
          )

        {:reply, :ok, state |> enqueue_probe(key, decl) |> start_probes()}
    end
  end

  def handle_call({:refresh, keys, id}, _from, state) do
    case Enum.find(visible(state, keys), fn {_key, decl} -> decl.id == id end) do
      nil ->
        {:reply, {:error, "unknown server"}, state}

      {key, decl} ->
        if server_disabled?(state.scopes[key], id) do
          {:reply, {:error, "server is disabled"}, state}
        else
          stop_client(key, id, :refresh)
          {:reply, :ok, state |> enqueue_probe(key, decl) |> start_probes()}
        end
    end
  end

  def handle_call({:auth_target, keys, id}, _from, state) do
    reply =
      case Enum.find(visible(state, keys), fn {_key, decl} -> decl.id == id end) do
        nil -> {:error, "unknown server #{id}"}
        {_key, decl} -> auth_target(decl)
      end

    {:reply, reply, state}
  end

  @impl true
  def handle_cast({:restart_resource, resource}, state) do
    state =
      for {key, scope} <- state.scopes,
          decl <- Map.values(scope.declarations),
          not server_disabled?(scope, decl.id),
          resource(decl) == resource,
          reduce: state do
        acc ->
          stop_client(key, decl.id, :auth)
          enqueue_probe(acc, key, decl)
      end

    publish()
    {:noreply, start_probes(state)}
  end

  def handle_cast({:put_catalog, key, id, tools, info, digest}, state) do
    case get_in(state.scopes, [key, :declarations, id]) do
      %{digest: ^digest} = decl ->
        persist(fn ->
          Store.upsert_mcp_catalog(%{
            scope_key: key,
            server_id: id,
            config_digest: decl.digest,
            yach_version: Application.spec(:yach, :vsn) |> to_string(),
            server_info: info,
            tools: tools
          })
        end)

        :telemetry.execute([:yach, :mcp, :catalog, :refresh], %{}, %{
          scope_key: key,
          server_id: id,
          tool_count: length(tools)
        })

        state = state |> put_tools(key, id, tools, info) |> register_direct(key, id)
        publish()
        {:noreply, state}

      _removed_or_redeclared ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:probed, key, id, digest, result}, state) do
    state = %{state | probing: state.probing - 1}

    state =
      case {result, get_in(state.scopes, [key, :declarations, id])} do
        {{:error, reason}, %{digest: ^digest}} ->
          prefix = "#{id}: probe failed: "
          issue = prefix <> reason
          # A new failure replaces the last one; other issues stay.
          fresh = fn issues ->
            Enum.reject(issues, &String.starts_with?(&1, prefix)) ++ [issue]
          end

          update_scope(state, key, &%{&1 | issues: Map.update(&1.issues, id, [issue], fresh)})

        _other ->
          state
      end

    {:noreply, start_probes(state)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    for {key, scope} <- state.scopes, id <- Map.keys(scope.declarations), do: stop_owner(key, id)
    :ok
  end

  ## Reconciliation

  defp apply_scope(state, key, root, {:error, message}, _rows) do
    state |> ensure_scope(key, root) |> update_scope(key, &%{&1 | config_error: message})
  end

  defp apply_scope(state, key, root, {:ok, report}, rows) do
    state =
      state
      |> ensure_scope(key, root)
      |> update_scope(key, &%{&1 | root: root, config_error: nil, warnings: report.warnings})

    old = state.scopes[key].declarations
    new_ids = Enum.map(report.declarations, & &1.id)

    state = Enum.reduce(Map.keys(old) -- new_ids, state, &remove_server(&2, key, &1))

    state =
      Enum.reduce(report.declarations, state, fn decl, acc ->
        case old[decl.id] do
          %{digest: digest} when digest == decl.digest ->
            acc

          nil ->
            add_server(acc, key, decl, rows)

          _changed ->
            stale = search_tools(acc.scopes[key], decl.id)
            acc |> remove_server(key, decl.id) |> add_server(key, decl, [], stale)
        end
      end)

    sync_proxy(state, key)
  end

  defp ensure_scope(state, key, _root) when is_map_key(state.scopes, key), do: state

  defp ensure_scope(state, key, root) do
    tools = persist(fn -> Store.list_mcp_disabled_tools([key]) end, [])
    servers = persist(fn -> Store.list_mcp_disabled_servers([key]) end, [])
    lifecycles = persist(fn -> Store.list_mcp_server_lifecycles([key]) end, [])

    disabled =
      for {_key, id, name} <- tools, reduce: %{} do
        map -> Map.update(map, id, MapSet.new([name]), &MapSet.put(&1, name))
      end

    scope = %{
      root: root,
      declarations: %{},
      catalogs: %{},
      stale: %{},
      disabled: disabled,
      disabled_servers: MapSet.new(servers, fn {_key, id} -> id end),
      lifecycles: Map.new(lifecycles, fn {_key, id, lifecycle} -> {id, lifecycle} end),
      warnings: [],
      issues: %{},
      config_error: nil
    }

    put_in(state.scopes[key], scope)
  end

  defp update_scope(state, key, fun), do: %{state | scopes: Map.update!(state.scopes, key, fun)}

  defp add_server(state, key, decl, rows, stale \\ nil) do
    decl = %{decl | lifecycle: Map.get(state.scopes[key].lifecycles, decl.id, decl.lifecycle)}
    start_owner(key, decl)

    state =
      update_scope(state, key, &%{&1 | declarations: Map.put(&1.declarations, decl.id, decl)})

    digest = decl.digest

    state =
      case Enum.find(rows, &(&1.server_id == decl.id)) do
        %{config_digest: ^digest} = row ->
          state
          |> put_tools(key, decl.id, row.tools, row.server_info)
          |> register_direct(key, decl.id)

        %{tools: tools} ->
          put_stale(state, key, decl.id, tools)

        nil ->
          put_stale(state, key, decl.id, stale)
      end

    if server_disabled?(state.scopes[key], decl.id), do: state, else: activate(state, key, decl)
  end

  defp activate(state, key, decl) do
    if decl.lifecycle == :keep_alive do
      Task.Supervisor.start_child(state.tasks, fn ->
        safe_ensure_ready(key, decl, :keep_alive)
      end)
    end

    if cached_tools(state.scopes[key], decl.id),
      do: state,
      else: enqueue_probe(state, key, decl)
  end

  defp remove_server(state, key, id) do
    decl = state.scopes[key].declarations[id]
    stop_client(key, id, :removed)
    stop_owner(key, id)
    unregister_direct(key, decl)
    persist(fn -> Store.delete_mcp_catalog(key, id) end)

    update_scope(state, key, fn scope ->
      %{
        scope
        | declarations: Map.delete(scope.declarations, id),
          catalogs: Map.delete(scope.catalogs, id),
          stale: Map.delete(scope.stale, id),
          issues: Map.delete(scope.issues, id)
      }
    end)
  end

  defp start_owner(key, decl) do
    spec = {Server, declaration: decl, scope_key: key}

    case DynamicSupervisor.start_child(Yach.MCP.ServerSupervisor, spec) do
      {:ok, _pid} ->
        :ok

      {:error, {:already_started, pid}} ->
        DynamicSupervisor.terminate_child(Yach.MCP.ServerSupervisor, pid)
        {:ok, _pid} = DynamicSupervisor.start_child(Yach.MCP.ServerSupervisor, spec)
        :ok
    end
  end

  defp stop_owner(key, id) do
    case GenServer.whereis(Server.name(key, id)) do
      nil -> :ok
      pid -> DynamicSupervisor.terminate_child(Yach.MCP.ServerSupervisor, pid)
    end
  end

  defp resource(decl) do
    case OAuth.resource_of(decl) do
      {:ok, resource} -> resource
      _none_or_error -> nil
    end
  end

  defp auth_target(%{transport: {:http, %{oauth: oauth}}} = decl) do
    with {:ok, resource} <- OAuth.resource_of(decl),
         {:ok, client_id} <- resolve_optional(oauth.client_id),
         {:ok, client_secret} <- resolve_optional(oauth.client_secret) do
      {:ok,
       %{id: decl.id, resource: resource, client_id: client_id, client_secret: client_secret}}
    else
      :none -> {:error, "#{decl.id} does not use OAuth"}
      {:error, message} -> {:error, "#{decl.id}: #{message}"}
    end
  end

  defp auth_target(decl), do: {:error, "#{decl.id} does not use OAuth"}

  defp resolve_optional(nil), do: {:ok, nil}
  defp resolve_optional(value), do: Config.resolve(value)

  defp stop_client(key, id, reason) do
    Server.stop(Server.name(key, id), reason)
  catch
    :exit, _reason -> :ok
  end

  defp set_owner_lifecycle(key, id, lifecycle) do
    Server.set_lifecycle(Server.name(key, id), lifecycle)
  catch
    :exit, _reason -> :ok
  end

  defp sync_proxy(state, key) do
    if map_size(state.scopes[key].declarations) > 0 do
      Yach.Tool.Registry.register_scoped(Entry.from_module(Yach.Tools.MCP), key, "mcp")
    else
      Registry.unregister(Yach.Tool.Registry, {key, "mcp", "mcp"})
    end

    state
  end

  ## Probes

  defp enqueue_probe(state, key, decl),
    do: %{state | probe_queue: state.probe_queue ++ [{key, decl}]}

  defp start_probes(%{probe_queue: [{key, decl} | rest], probing: probing} = state)
       when probing < @max_probes do
    if probe_current?(state, key, decl) do
      catalog = self()

      Task.Supervisor.start_child(state.tasks, fn ->
        send(catalog, {:probed, key, decl.id, decl.digest, probe(key, decl)})
      end)

      start_probes(%{state | probe_queue: rest, probing: probing + 1})
    else
      start_probes(%{state | probe_queue: rest})
    end
  end

  defp start_probes(state), do: state

  # A queued entry is skipped once its server is disabled, removed or redeclared.
  defp probe_current?(state, key, %{id: id, digest: digest}) do
    case state.scopes[key] do
      %{declarations: %{^id => %{digest: ^digest}}} = scope -> not server_disabled?(scope, id)
      _other -> false
    end
  end

  defp probe(key, decl) do
    name = Server.name(key, decl.id)

    with :ok <- safe_ensure_ready(key, decl, :probe) do
      Server.stop(name, :probe)

      :ok
    end
  catch
    :exit, _reason -> {:error, "owner unavailable"}
  end

  defp safe_ensure_ready(key, decl, reason) do
    case Server.ensure_ready(Server.name(key, decl.id), decl.start_timeout, reason) do
      {:ok, _client} -> :ok
      {:error, %{reason: reason}} -> {:error, reason}
    end
  catch
    :exit, _reason -> {:error, "owner unavailable"}
  end

  ## Catalog data and direct tools

  defp put_tools(state, key, id, tools, info),
    do:
      update_scope(
        state,
        key,
        &%{
          &1
          | catalogs: Map.put(&1.catalogs, id, %{tools: tools, server_info: info}),
            stale: Map.delete(&1.stale, id)
        }
      )

  defp put_stale(state, _key, _id, nil), do: state

  defp put_stale(state, key, id, tools),
    do: update_scope(state, key, &%{&1 | stale: Map.put(&1.stale, id, tools)})

  defp cached_tools(scope, id), do: get_in(scope, [:catalogs, id, :tools])

  defp search_tools(scope, id), do: cached_tools(scope, id) || scope.stale[id]

  defp stale_tool(scope, id, tool) do
    if cached_tools(scope, id),
      do: tool,
      else: Enum.find(scope.stale[id] || [], tool, &(&1["name"] == tool["name"]))
  end

  defp put_server_enabled(scope, id, enabled?) do
    set =
      if enabled?,
        do: MapSet.delete(scope.disabled_servers, id),
        else: MapSet.put(scope.disabled_servers, id)

    %{scope | disabled_servers: set}
  end

  defp put_tool_enabled(scope, id, name, enabled?) do
    set = disabled(scope, id)
    set = if enabled?, do: MapSet.delete(set, name), else: MapSet.put(set, name)
    %{scope | disabled: Map.put(scope.disabled, id, set)}
  end

  defp disabled(scope, id), do: Map.get(scope.disabled, id, MapSet.new())
  defp server_disabled?(scope, id), do: MapSet.member?(scope.disabled_servers, id)

  defp disabled?(scope, id, name),
    do: server_disabled?(scope, id) or MapSet.member?(disabled(scope, id), name)

  defp register_direct(state, key, id) do
    scope = state.scopes[key]
    decl = scope.declarations[id]
    unregister_direct(key, decl)
    taken = taken_names(scope.root || state.home)

    issues =
      Enum.flat_map(decl.direct_tools, &direct_tool_issues(&1, key, id, scope, taken))

    update_scope(state, key, &%{&1 | issues: Map.put(&1.issues, id, issues)})
  end

  defp direct_tool_issues(name, key, id, scope, taken) do
    full = "#{id}__#{name}"
    tool = Enum.find(cached_tools(scope, id) || [], &(&1["name"] == name))

    cond do
      disabled?(scope, id, name) ->
        []

      tool == nil ->
        ["#{id}: direct tool #{name} is not in the catalog"]

      not Regex.match?(@provider_name, full) ->
        ["#{id}: direct tool #{full} is not a valid tool name"]

      full in taken ->
        ["#{id}: direct tool #{full} collides with an existing tool"]

      true ->
        register_direct_tool(tool, key, id, full)
    end
  end

  defp register_direct_tool(tool, key, id, full) do
    case Yach.Tool.Registry.register_scoped(tool_entry(key, id, tool), key, "mcp") do
      :ok ->
        []

      {:error, reason} ->
        ["#{id}: direct tool #{full} not registered: #{inspect(reason)}"]
    end
  end

  defp unregister_direct(key, decl) do
    for name <- decl.direct_tools,
        do: Registry.unregister(Yach.Tool.Registry, {key, "mcp", "#{decl.id}__#{name}"})
  end

  defp taken_names(cwd) do
    tools = persist(fn -> Yach.Plugins.entries(cwd).tools end, Yach.Tool.Registry.list())
    for entry <- tools, not match?({Yach.MCP, _, _}, entry.dispatch), do: entry.spec.name
  end

  defp tool_entry(key, id, tool) do
    %Entry{
      spec: %{
        name: "#{id}__#{tool["name"]}",
        description: description(tool, id),
        parameters: tool["inputSchema"] || %{"type" => "object"}
      },
      dispatch: {Yach.MCP, :call_tool, [key, id, tool["name"]]}
    }
  end

  defp description(%{"description" => text}, _id) when is_binary(text) and text != "", do: text
  defp description(tool, id), do: "#{tool["name"]} from MCP server #{id}"

  ## Lookup

  defp visible(state, keys) do
    keys
    |> Enum.sort_by(&(&1 == @global))
    |> Enum.flat_map(fn key ->
      case state.scopes[key] do
        nil ->
          []

        scope ->
          scope.declarations |> Map.values() |> Enum.sort_by(& &1.id) |> Enum.map(&{key, &1})
      end
    end)
    |> Enum.uniq_by(fn {_key, decl} -> decl.id end)
  end

  defp find_tool(state, keys, name) do
    with [id, tool_name] <- String.split(name, "__", parts: 2),
         {key, decl} <- Enum.find(visible(state, keys), fn {_key, decl} -> decl.id == id end) do
      find_cached_tool(state.scopes[key], key, id, decl, tool_name)
    else
      _ -> :error
    end
  end

  defp find_cached_tool(scope, key, id, decl, tool_name) do
    case cached_tools(scope, id) do
      nil -> declared_tool(scope, key, id, decl, tool_name)
      tools -> matched_tool(scope, key, id, decl, tools, tool_name)
    end
  end

  defp declared_tool(scope, key, id, decl, tool_name) do
    if server_disabled?(scope, id), do: :error, else: {:ok, key, decl, %{"name" => tool_name}}
  end

  defp matched_tool(scope, key, id, decl, tools, tool_name) do
    case Enum.find(tools, &(&1["name"] == tool_name)) do
      nil -> :error
      tool -> if disabled?(scope, id, tool_name), do: :error, else: {:ok, key, decl, tool}
    end
  end

  defp declared?(state, keys, name) do
    case String.split(name, "__", parts: 2) do
      [id, _tool] -> Enum.any?(visible(state, keys), fn {_key, decl} -> decl.id == id end)
      _other -> false
    end
  end

  defp decide(:all, _annotations), do: :confirm
  defp decide(:none, _annotations), do: :pass

  defp decide(:destructive, annotations) do
    cond do
      annotations["readOnlyHint"] == true -> :pass
      annotations["destructiveHint"] == false -> :pass
      true -> :confirm
    end
  end

  defp matcher(""), do: fn _text -> true end

  defp matcher("/" <> rest = query) when byte_size(query) > 2 do
    if String.ends_with?(rest, "/"),
      do: compile_matcher(String.trim_trailing(rest, "/")),
      else: words_matcher(query)
  end

  defp matcher(query), do: words_matcher(query)

  defp compile_matcher(source) do
    case Regex.compile(source) do
      {:ok, regex} -> &Regex.match?(regex, &1)
      {:error, _} -> &match_nothing/1
    end
  end

  defp match_nothing(_text), do: false

  defp words_matcher(query) do
    words = query |> String.downcase() |> String.split()
    fn text -> Enum.all?(words, &String.contains?(String.downcase(text), &1)) end
  end

  defp summary(description) do
    line = description |> String.split("\n", parts: 2) |> hd()
    if String.length(line) > 120, do: String.slice(line, 0, 120), else: line
  end

  defp warnings(scope, id) do
    config = Enum.filter(scope.warnings, &String.starts_with?(&1, "#{id}:"))
    error = if scope.config_error, do: ["config error: #{scope.config_error}"], else: []
    config ++ Map.get(scope.issues, id, []) ++ error
  end

  defp persist(fun, fallback \\ :ok) do
    fun.()
  rescue
    error ->
      Logger.warning("MCP catalog storage failed: #{Exception.message(error)}")
      fallback
  catch
    :exit, reason ->
      Logger.warning("MCP catalog storage failed: #{inspect(reason)}")
      fallback
  end

  defp publish, do: Phoenix.PubSub.broadcast(Yach.PubSub, topic(), {:mcp, :changed})
end
