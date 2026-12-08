defmodule Yach.Plugins do
  @moduledoc """
  Tracks expected plugin manifests, instance readiness and routing.

  One instance exists per declaration per scope (`"global"` or
  `"project:<root>"`). An instance with a matching installation row gets a
  `Yach.Plugin.Node` owner; without one it is `:needs_install`. Everything a
  plugin contributes (tools, commands, hooks and listeners) is derived here
  from its installed manifest while its node is `:ready`.

  Names are checked before a node boots, against built-ins, MCP tools and the
  plugins already running or booting, so among plugins that start together
  the earlier declaration keeps a contested name and the later one is
  `:failed` without booting.

  `install_missing/2` builds `:needs_install` plugins in background tasks.
  While one builds it is `:installing`; a failed build leaves it
  `:needs_install` with the reason, and the next request tries again.

  `set_enabled/3` stops a plugin until it is started again. A `:stopped`
  plugin is treated as absent: it contributes nothing, frees its names and
  never gates readiness, whether it is installed or not. The stop is stored
  per scope and survives reloads and restarts.

  Readiness is one predicate per session scope list: every declaration
  installed and every plugin that declares a hook `:ready`, otherwise tools
  and model requests fail closed while commands and diagnostics keep working.
  Listeners never gate readiness: `listeners/1` returns those of ready
  plugins only.

  A node that fails to boot, or dies within 10 s of becoming ready, is started
  again; the third such failure in a row leaves the plugin `:failed` until
  `restart/2` or a new installation.

  Configuration and installation rows are read in the caller of `reload/1`,
  never inside this server, which keeps every handler in memory;
  builds run in the caller of `install/2` and `update/3` or in the tasks of
  `install_missing/2`, which hand the new row back. Owners are stopped
  from a task so a slow bootstrap never blocks the catalog, and every message
  from an owner carries its pid so a stale message cannot touch a newer owner.
  Status changes are published on `topic/1` as `{:plugins, :changed}` and
  stopped or lost nodes as `{:plugins, :node_down, plugin_id}`.
  """
  use GenServer

  alias Yach.A2A.Directory
  alias Yach.MCP.Catalog
  alias Yach.Plugin.Build
  alias Yach.Plugin.Call
  alias Yach.Plugin.Config
  alias Yach.ProjectTrust
  alias Yach.Store

  @global "global"
  @max_failures 3
  @stable_ms 10_000
  @install_wait_ms 300_000

  @type hook_ref :: %{
          plugin_id: String.t(),
          hook_id: String.t(),
          event: String.t(),
          timeout: pos_integer(),
          node: node()
        }

  @type listener_ref :: %{
          plugin_id: String.t(),
          listener_id: String.t(),
          event: String.t(),
          timeout: pos_integer(),
          node: node()
        }

  @type snapshot :: %{
          scope_keys: [String.t()],
          safety: boolean(),
          hooks: [hook_ref()],
          tools: [Yach.Tool.Entry.t()],
          commands: [Yach.Command.Entry.t()]
        }

  @doc "Starts the plugin catalog, registered under its module name."
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Reads the global config and, when `cwd` is trusted, the project config plus
  the installation rows for those scopes, then reconciles. Reloads the MCP
  catalog for `cwd` too; it reports its own errors.
  """
  @spec reload(Path.t()) :: :ok | {:error, term()}
  def reload(cwd) do
    result = reload_plugins(cwd)
    Catalog.reload(cwd)
    Directory.reload(cwd)
    result
  end

  defp reload_plugins(cwd) do
    project_key = ProjectTrust.scope_key(cwd)

    with home when is_binary(home) <- call(:home, {:error, :catalog_unavailable}),
         {:ok, global} <- Config.load(config_path(home)),
         {:ok, project} <- project_config(cwd) do
      scopes = [{@global, %{root: nil, config: global}}]

      scopes =
        if project, do: scopes ++ [{project_key, %{root: cwd, config: project}}], else: scopes

      keys = Enum.map(scopes, &elem(&1, 0))
      rows = Store.list_plugin_installs(keys)
      disabled = Store.list_disabled_plugins(keys)
      call({:apply, project_key, scopes, rows, disabled}, {:error, :catalog_unavailable})
    end
  end

  defp config_path(dir), do: Path.join([dir, ".yach", "plugins.exs"])

  defp project_config(cwd) do
    if ProjectTrust.trusted?(cwd),
      do: Config.load(config_path(cwd)),
      else: {:ok, nil}
  end

  @doc "The effective hooks, tools and commands for an action in `cwd`, or why policy is unavailable."
  @spec snapshot(Path.t()) ::
          {:ok, snapshot()} | {:error, Yach.Error.Plugin.Unavailable.t()}
  def snapshot(cwd) do
    call(
      {:snapshot, ProjectTrust.scope_keys(cwd)},
      {:error, unavailable("plugin catalog unavailable")}
    )
  end

  @doc """
  Built-in tools and commands followed by those of the ready plugins visible
  from `cwd`, in effective order. A project declaration hides the global
  plugin with the same id, so its entries are not listed. MCP tools come last,
  project scope first and one per name, since the `mcp` proxy is registered
  in every scope that declares a server.
  """
  @spec entries(Path.t()) :: %{tools: [Yach.Tool.Entry.t()], commands: [Yach.Command.Entry.t()]}
  def entries(cwd) do
    call({:entries, ProjectTrust.scope_keys(cwd)}, %{
      tools: Yach.Tool.Registry.list(),
      commands: Yach.Command.Registry.list()
    })
  end

  @type plugin :: %{
          id: String.t(),
          scope: :global | :project,
          status: atom(),
          reason: String.t() | nil,
          manifest: map() | nil,
          artifact: Path.t() | nil,
          disable_hooks: [String.t()]
        }

  @doc """
  Lists plugins visible from `cwd` with their scope, status and failure
  reason; returns `[]` when the catalog is unavailable. `manifest` is the
  installed wire manifest and `artifact` its directory, both `nil` until the
  plugin is installed.
  """
  @spec list(Path.t()) :: [plugin()]
  def list(cwd), do: call({:list, ProjectTrust.scope_keys(cwd)}, [])

  @doc """
  One plugin of `list/1` plus the `skills` and `agents` read from its
  artifact and its `settings` as `Yach.Settings.list/0` entries, whether it
  is running or not.
  """
  @spec details(Path.t(), String.t()) ::
          {:ok,
           %{
             skills: [Yach.Skill.t()],
             agents: [Yach.Agent.t()],
             settings: [Yach.Settings.entry()]
           }}
          | {:error, :unknown_plugin}
  def details(cwd, id) do
    case Enum.find(list(cwd), &(&1.id == id)) do
      nil ->
        {:error, :unknown_plugin}

      %{manifest: nil} = plugin ->
        {:ok, Map.merge(plugin, %{skills: [], agents: [], settings: []})}

      plugin ->
        settings =
          Enum.filter(Yach.Settings.list(), &String.starts_with?(&1.key, "plugins.#{id}."))

        {:ok,
         Map.merge(plugin, %{
           skills: Yach.Skills.scan(resource_dirs(plugin, "skills", &Build.resource_path/1)),
           agents:
             Yach.Agents.scan(resource_dirs(plugin, "agents", &Build.agent_resource_path/1)),
           settings: settings
         })}
    end
  end

  defp resource_dirs(plugin, kind, path) do
    for {_dir, index} <- Enum.with_index(plugin.manifest[kind]),
        do: {:plugin, Path.join(plugin.artifact, path.(index)), plugin.id}
  end

  @doc "Skill directories of ready plugins visible from `cwd`, in effective order."
  @spec skill_dirs(Path.t()) :: [{String.t(), Path.t()}]
  def skill_dirs(cwd), do: call({:skill_dirs, ProjectTrust.scope_keys(cwd)}, [])

  @doc "Agent directories of ready plugins visible from `cwd`, in effective order."
  @spec agent_dirs(Path.t()) :: [{String.t(), Path.t()}]
  def agent_dirs(cwd), do: call({:agent_dirs, ProjectTrust.scope_keys(cwd)}, [])

  @doc "Listeners of ready plugins visible from `cwd`, in effective order."
  @spec listeners(Path.t()) :: [listener_ref()]
  def listeners(cwd), do: call({:listeners, ProjectTrust.scope_keys(cwd)}, [])

  # The catalog restarts with its supervisor; callers then fail closed rather
  # than crash with it.
  defp call(message, fallback) do
    GenServer.call(__MODULE__, message)
  catch
    :exit, _reason -> fallback
  end

  @doc "Builds every `:needs_install` plugin visible from `cwd` and reloads."
  @spec install(Path.t(), keyword()) ::
          {:ok, [{String.t(), :ok | {:error, term()}}]} | {:error, term()}
  def install(cwd, opts) do
    with :ok <- reload(cwd) do
      scope_keys = ProjectTrust.scope_keys(cwd)
      build(cwd, GenServer.call(__MODULE__, {:visible, scope_keys, nil, :needs_install}), opts)
    end
  end

  @doc """
  Starts a background build of every `:needs_install` plugin visible from
  `cwd` and returns at once. Each plugin boots when its build is done. Call
  it after `reload/1`; a plugin that is already building is left alone.
  Option `build:` replaces `Yach.Plugin.Build.run/2`.
  """
  @spec install_missing(Path.t(), keyword()) :: :ok
  def install_missing(cwd, opts \\ []) do
    builder = Keyword.get(opts, :build, &Build.run/2)
    call({:install_missing, ProjectTrust.scope_keys(cwd), builder}, :ok)
  end

  @doc """
  Waits until no plugin visible from `cwd` is `:installing`, at most
  `timeout` ms (5 minutes by default). Model requests call it so a prompt
  sent during a build waits for the plugin rather than failing.
  """
  @spec await_installs(Path.t(), non_neg_integer()) :: :ok
  def await_installs(cwd, timeout \\ @install_wait_ms) do
    if timeout > 0 and Enum.any?(list(cwd), &(&1.status == :installing)) do
      Process.sleep(100)
      await_installs(cwd, timeout - 100)
    else
      :ok
    end
  end

  @doc """
  Builds `entry`, a Mix dependency tuple, and once the build works declares
  it in the global `plugins.exs` (the project's with `project: true`), then
  reloads. An entry of the same plugin is replaced. Returns the file written.
  Options `:into` and `:build` are those of `install/2`.
  """
  @spec add(Path.t(), tuple(), keyword()) :: {:ok, Path.t()} | {:error, term()}
  def add(cwd, entry, opts) do
    home = GenServer.call(__MODULE__, :home)
    builder = Keyword.get(opts, :build, &Build.run/2)
    build_opts = Keyword.take(opts, [:into]) ++ [home: home]

    with {:ok, scope_key, path} <- config_file(cwd, home, opts[:project]),
         {:ok, declaration} <- Config.declaration(entry, Path.dirname(path)),
         instance = %{key: {scope_key, declaration.id}, declaration: declaration},
         {:ok, _row} <- build_one(instance, builder, build_opts),
         :ok <- Config.put(path, entry),
         :ok <- reload(cwd) do
      Build.prune(home, Store.plugin_artifact_digests())
      {:ok, path}
    end
  end

  @doc """
  Removes plugin `id` from the global `plugins.exs` (the project's with
  `project: true`) along with its installation, then reloads. Returns the
  file written.
  """
  @spec remove(Path.t(), String.t(), keyword()) ::
          {:ok, Path.t()} | {:error, :not_declared | :untrusted_project | term()}
  def remove(cwd, id, opts) do
    home = GenServer.call(__MODULE__, :home)

    with {:ok, scope_key, path} <- config_file(cwd, home, opts[:project]),
         :ok <- Config.delete(path, id),
         :ok <- Store.delete_plugin_install(scope_key, id),
         :ok <- reload(cwd) do
      Build.prune(home, Store.plugin_artifact_digests())
      {:ok, path}
    end
  end

  defp config_file(cwd, home, project?) do
    cond do
      !project? -> {:ok, @global, config_path(home)}
      ProjectTrust.trusted?(cwd) -> {:ok, ProjectTrust.scope_key(cwd), config_path(cwd)}
      true -> {:error, :untrusted_project}
    end
  end

  @doc "Re-resolves and rebuilds one plugin visible from `cwd`, then reloads."
  @spec update(Path.t(), String.t(), keyword()) ::
          {:ok, [{String.t(), :ok | {:error, term()}}]} | {:error, :unknown_plugin | term()}
  def update(cwd, id, opts) do
    with :ok <- reload(cwd) do
      case GenServer.call(__MODULE__, {:visible, ProjectTrust.scope_keys(cwd), [id], nil}) do
        [] -> {:error, :unknown_plugin}
        targets -> build(cwd, targets, opts)
      end
    end
  end

  defp build(cwd, instances, opts) do
    home = GenServer.call(__MODULE__, :home)
    builder = Keyword.get(opts, :build, &Build.run/2)

    results =
      for instance <- instances do
        build_opts = Keyword.take(opts, [:into]) ++ [home: home]

        result = with {:ok, _row} <- build_one(instance, builder, build_opts), do: :ok
        {instance.declaration.id, result}
      end

    with :ok <- reload(cwd) do
      Build.prune(home, Store.plugin_artifact_digests())
      {:ok, results}
    end
  end

  defp build_one(instance, builder, build_opts) do
    with {:ok, built} <- builder.(instance.declaration, build_opts),
         do: Store.upsert_plugin_install(row(instance, built))
  end

  defp row(instance, built) do
    %{
      scope_key: elem(instance.key, 0),
      plugin_id: instance.declaration.id,
      source: source(instance.declaration),
      artifact_digest: built.digest,
      manifest: built.manifest,
      yach_version: :yach |> Application.spec(:vsn) |> to_string()
    }
  end

  @doc "Restarts an installed plugin visible from `cwd`, clearing its failure count; returns `:ok` or an error if it cannot be restarted."
  @spec restart(Path.t(), String.t()) ::
          :ok | {:error, :unknown_plugin | :needs_install | :stopped | :catalog_unavailable}
  def restart(cwd, id),
    do: call({:restart, ProjectTrust.scope_keys(cwd), id}, {:error, :catalog_unavailable})

  @doc """
  Stops (`false`) or starts (`true`) a plugin visible from `cwd` and stores
  the choice in the plugin's own scope, so stopping a global plugin stops it
  in every project. A started plugin that is not installed is left
  `:needs_install`; call `install_missing/2` to build it.
  """
  @spec set_enabled(Path.t(), String.t(), boolean()) ::
          :ok | {:error, :unknown_plugin | :catalog_unavailable}
  def set_enabled(cwd, id, enabled?) do
    case call({:visible, ProjectTrust.scope_keys(cwd), [id], nil}, :down) do
      :down ->
        {:error, :catalog_unavailable}

      [] ->
        {:error, :unknown_plugin}

      [%{key: {scope_key, _id} = key}] ->
        Store.set_plugin_enabled(scope_key, id, enabled?)
        call({:set_enabled, key, enabled?}, {:error, :catalog_unavailable})
    end
  end

  @doc "Returns the project PubSub topic for plugin changes at `cwd`."
  @spec topic(Path.t()) :: String.t()
  def topic(cwd), do: "plugins:" <> ProjectTrust.scope_key(cwd)

  @doc "Subscribes the caller to the global topic and `cwd`'s project topic."
  @spec subscribe(Path.t()) :: :ok
  def subscribe(cwd) do
    :ok = Phoenix.PubSub.subscribe(Yach.PubSub, "plugins:" <> @global)
    Phoenix.PubSub.subscribe(Yach.PubSub, topic(cwd))
  end

  ## Server

  @impl true
  def init(opts) do
    home =
      Keyword.get(opts, :home) || Application.get_env(:yach, :plugins_home) ||
        System.user_home!()

    {:ok, %{home: home, scopes: %{}, instances: %{}, next_number: 1}, {:continue, :announce}}
  end

  # A restarted catalog has no scopes; live sessions re-attach on this.
  @impl true
  def handle_continue(:announce, state) do
    Phoenix.PubSub.broadcast(Yach.PubSub, "plugins:" <> @global, {:plugins, :restarted})
    {:noreply, state}
  end

  @impl true
  def handle_call(:home, _from, state), do: {:reply, state.home, state}

  def handle_call({:apply, project_key, scopes, rows, disabled}, _from, state) do
    scopes =
      Enum.reduce(scopes, Map.delete(state.scopes, project_key), fn {key, scope}, acc ->
        scope =
          Map.merge(scope, %{
            rows: Enum.filter(rows, &(&1.scope_key == key)),
            disabled: for({^key, id} <- disabled, into: MapSet.new(), do: id)
          })

        Map.put(acc, key, scope)
      end)

    {:reply, :ok, reconcile(%{state | scopes: scopes})}
  end

  def handle_call({:set_enabled, {scope, id} = key, enabled?}, _from, state) do
    case state.instances do
      %{^key => instance} ->
        change = if enabled?, do: &MapSet.delete/2, else: &MapSet.put/2
        state = update_in(state.scopes[scope].disabled, &change.(&1, id))
        row = Enum.find(state.scopes[scope].rows, &(&1.plugin_id == id))
        state = reconcile_instance(state, key, instance.declaration, instance.order, row)
        {:reply, :ok, publish(state)}

      _gone ->
        {:reply, {:error, :unknown_plugin}, state}
    end
  end

  def handle_call({:snapshot, scope_keys}, _from, state) do
    {:reply, build_snapshot(state, scope_keys), state}
  end

  def handle_call({:entries, scope_keys}, _from, state) do
    {:reply, visible_entries(visible(state, scope_keys), scope_keys), state}
  end

  def handle_call({:list, scope_keys}, _from, state) do
    list =
      for instance <- visible(state, scope_keys) do
        %{
          id: instance.declaration.id,
          scope: if(elem(instance.key, 0) == @global, do: :global, else: :project),
          status: instance.status,
          reason: instance.reason,
          manifest: instance.install && instance.install.manifest,
          artifact:
            instance.install &&
              Path.join(Build.artifacts_dir(state.home), instance.install.artifact_digest),
          disable_hooks: instance.declaration.disable_hooks
        }
      end

    {:reply, list, state}
  end

  def handle_call({:listeners, scope_keys}, _from, state) do
    listeners =
      for %{status: :ready} = instance <- visible(state, scope_keys),
          listener <- refs(instance, "listeners", :listener_id),
          do: listener

    {:reply, listeners, state}
  end

  def handle_call({:skill_dirs, scope_keys}, _from, state) do
    dirs =
      for %{status: :ready, install: install, declaration: %{id: id}} <-
            visible(state, scope_keys),
          artifact = Path.join(Build.artifacts_dir(state.home), install.artifact_digest),
          {_skill, index} <- Enum.with_index(install.manifest["skills"]),
          do: {id, Path.join(artifact, Build.resource_path(index))}

    {:reply, dirs, state}
  end

  def handle_call({:agent_dirs, scope_keys}, _from, state) do
    dirs =
      for %{status: :ready, install: install, declaration: %{id: id}} <-
            visible(state, scope_keys),
          artifact = Path.join(Build.artifacts_dir(state.home), install.artifact_digest),
          {_agent, index} <- Enum.with_index(install.manifest["agents"]),
          do: {id, Path.join(artifact, Build.agent_resource_path(index))}

    {:reply, dirs, state}
  end

  def handle_call({:visible, scope_keys, ids, status}, _from, state) do
    instances =
      for instance <- visible(state, scope_keys),
          ids == nil or instance.declaration.id in ids,
          status == nil or instance.status == status,
          do: instance

    {:reply, instances, state}
  end

  def handle_call({:install_missing, scope_keys, builder}, _from, state) do
    state =
      for %{status: :needs_install} = instance <- visible(state, scope_keys), reduce: state do
        acc -> start_build(acc, instance, builder)
      end

    {:reply, :ok, publish(state)}
  end

  def handle_call({:restart, scope_keys, id}, _from, state) do
    case Enum.find(visible(state, scope_keys), &(&1.declaration.id == id)) do
      nil ->
        {:reply, {:error, :unknown_plugin}, state}

      %{status: :stopped} ->
        {:reply, {:error, :stopped}, state}

      %{install: nil} ->
        {:reply, {:error, :needs_install}, state}

      instance ->
        {:reply, :ok, instance |> stop_owner() |> Map.put(:failures, 0) |> start(state)}
    end
  end

  @impl true
  def handle_cast({:node_ready, key, owner, node}, state) do
    from_owner(state, key, owner, fn instance ->
      telemetry(:register, instance)
      ready = %{status: :ready, reason: nil, node: node, ready_at: now()}
      publish(put_instance(state, Map.merge(instance, ready)))
    end)
  end

  def handle_cast({:installed, key, build, result}, state) do
    case {Map.fetch(state.instances, key), result} do
      {{:ok, %{build: ^build} = instance}, {:ok, row}} ->
        scope = elem(key, 0)
        rows = [row | Enum.reject(state.scopes[scope].rows, &(&1.plugin_id == row.plugin_id))]
        state = put_in(state.scopes[scope].rows, rows)
        state = put_instance(state, %{instance | build: nil})
        state = reconcile_instance(state, key, instance.declaration, instance.order, row)
        {:noreply, publish(state)}

      {{:ok, %{build: ^build} = instance}, {:error, reason}} ->
        {:noreply, publish(install_failed(state, instance, reason))}

      _stale ->
        {:noreply, state}
    end
  end

  def handle_cast({:node_failed, key, owner, reason}, state) do
    from_owner(state, key, owner, &retry(state, %{&1 | reason: reason}))
  end

  def handle_cast({:node_down, key, owner}, state) do
    from_owner(state, key, owner, fn instance ->
      state |> publish_down(instance) |> retry(%{instance | reason: "node down"})
    end)
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, reason}, state) do
    case Enum.find(Map.values(state.instances), &(pid in [&1.owner, &1.build])) do
      %{build: ^pid} = instance ->
        reason = "install crashed: #{Exception.format_exit(reason)}"
        {:noreply, publish(install_failed(state, instance, reason))}

      %{} = instance ->
        {:noreply, state |> publish_down(instance) |> retry(%{instance | reason: "owner exited"})}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp from_owner(state, key, owner, fun) do
    case Map.fetch(state.instances, key) do
      {:ok, %{owner: ^owner} = instance} -> {:noreply, fun.(instance)}
      _ -> {:noreply, state}
    end
  end

  ## Reconciliation

  defp reconcile(state) do
    desired =
      for {scope_key, %{config: config}} <- ordered_scopes(state),
          {declaration, order} <- Enum.with_index(config.plugins),
          do: {{scope_key, declaration.id}, declaration, order}

    desired_keys = Enum.map(desired, &elem(&1, 0))

    state =
      Enum.reduce(state.instances, state, fn {key, instance}, acc ->
        if key in desired_keys, do: acc, else: drop_instance(acc, instance)
      end)

    desired
    |> Enum.reduce(state, fn {key, declaration, order}, acc ->
      row = Enum.find(acc.scopes[elem(key, 0)].rows, &(&1.plugin_id == declaration.id))
      reconcile_instance(acc, key, declaration, order, row)
    end)
    |> publish()
  end

  defp ordered_scopes(state) do
    Enum.sort_by(state.scopes, fn {key, _} -> if(key == @global, do: 0, else: 1) end)
  end

  defp drop_instance(state, instance) do
    stop_owner(instance)
    %{state | instances: Map.delete(state.instances, instance.key)}
  end

  defp reconcile_instance(state, key, declaration, order, row) do
    instance = instance_for(state, key, declaration, order)
    installed? = row != nil and row.source == source(declaration)

    cond do
      stopped?(state, key) ->
        stopped = %{install: if(installed?, do: row), status: :stopped, reason: nil}
        put_instance(state, instance |> stop_owner() |> Map.merge(stopped))

      not installed? ->
        not_installed(state, instance, row)

      instance.status != :stopped and
          match?(%{artifact_digest: digest} when digest == row.artifact_digest, instance.install) ->
        put_instance(state, instance)

      true ->
        instance |> stop_owner() |> Map.merge(%{install: row, failures: 0}) |> start(state)
    end
  end

  # Without a row, an instance that is building, or waiting for the next try
  # after a failed build, stays as it is.
  defp not_installed(state, %{status: status} = instance, nil)
       when status in [:installing, :needs_install],
       do: put_instance(state, instance)

  defp not_installed(state, instance, row) do
    instance = stop_owner(instance)
    reason = if row, do: "declaration changed; reinstall", else: "not installed"
    put_instance(state, %{instance | install: nil, status: :needs_install, reason: reason})
  end

  # The task builds and stores the row, then hands it over: this server never
  # touches the database. A crash reaches `handle_info/2` through the monitor.
  defp start_build(state, instance, builder) do
    catalog = self()
    home = state.home

    {:ok, build} =
      Task.Supervisor.start_child(Yach.Plugin.Tasks, fn ->
        result =
          with {:ok, row} <- build_one(instance, builder, home: home) do
            Build.prune(home, Store.plugin_artifact_digests())
            {:ok, row}
          end

        GenServer.cast(catalog, {:installed, instance.key, self(), install_result(result)})
      end)

    Process.monitor(build)
    put_instance(state, %{instance | status: :installing, reason: nil, build: build})
  end

  defp install_result({:ok, row}), do: {:ok, row}

  defp install_result({:error, {stage, output}}) when is_atom(stage) and is_binary(output),
    do:
      {:error,
       "install failed at #{stage}: #{output |> String.trim() |> String.slice(-500..-1//1)}"}

  defp install_result({:error, other}), do: {:error, "install failed: #{inspect(other)}"}

  # A plugin stopped while it was building stays stopped.
  defp install_failed(state, instance, reason) do
    failed =
      if stopped?(state, instance.key),
        do: %{instance | build: nil},
        else: %{instance | build: nil, status: :needs_install, reason: reason}

    put_instance(state, failed)
  end

  defp stopped?(state, {scope, id}), do: id in state.scopes[scope].disabled

  defp instance_for(state, key, declaration, order) do
    case Map.fetch(state.instances, key) do
      {:ok, instance} ->
        %{instance | declaration: declaration, order: order}

      :error ->
        %{
          key: key,
          number: nil,
          order: order,
          declaration: declaration,
          install: nil,
          status: :pending,
          reason: nil,
          node: nil,
          owner: nil,
          failures: 0,
          ready_at: nil,
          build: nil
        }
    end
  end

  defp start(instance, state) do
    case check_names(state, instance) do
      :ok -> boot(instance, state)
      {:error, reason} -> fail(state, instance, reason)
    end
  end

  # NOTE: every boot gets a fresh node number. Owners are stopped
  # asynchronously, so reusing the old name could collide with a peer that is
  # still shutting down.
  defp boot(instance, state) do
    instance = %{instance | number: state.next_number}
    state = %{state | next_number: state.next_number + 1}

    spec = %{
      key: instance.key,
      number: instance.number,
      artifact_dir: Path.join(Build.artifacts_dir(state.home), instance.install.artifact_digest),
      manifest: instance.install.manifest,
      home: state.home,
      catalog: self()
    }

    {:ok, owner} =
      DynamicSupervisor.start_child(Yach.Plugin.Nodes, {Yach.Plugin.Node, instance: spec})

    Process.monitor(owner)
    instance = %{instance | status: :booting, reason: nil, owner: owner, node: nil, ready_at: nil}
    telemetry(:boot, instance)
    put_instance(state, instance)
  end

  # A failure counts as one in a row unless the node had been ready for
  # `@stable_ms`. Counting by time alone would never stop a plugin whose boot
  # takes longer to fail than the window.
  defp retry(state, instance) do
    stable? = instance.ready_at != nil and now() - instance.ready_at >= @stable_ms
    failures = if stable?, do: 1, else: instance.failures + 1
    instance = %{instance | failures: failures, ready_at: nil, owner: nil, node: nil}

    if failures < @max_failures do
      telemetry(:restart, instance)
      instance |> start(state) |> publish()
    else
      reason = "#{instance.reason} (#{@max_failures} failures in a row)"
      state |> fail(instance, reason) |> publish()
    end
  end

  defp fail(state, instance, reason) do
    failed = %{instance | status: :failed, reason: reason}
    telemetry(:failed, failed)
    put_instance(state, failed)
  end

  # NOTE: the owner may sit in a 30 s bootstrap; stopping it from a task keeps
  # the catalog responsive. The owner's later DOWN no longer matches any
  # tracked owner pid and is ignored, so sessions learn the node is gone from
  # the node_down published here.
  defp stop_owner(%{owner: owner} = instance) when is_pid(owner) do
    Task.Supervisor.start_child(Yach.Plugin.Tasks, fn ->
      DynamicSupervisor.terminate_child(Yach.Plugin.Nodes, owner)
    end)

    Phoenix.PubSub.broadcast(
      Yach.PubSub,
      "plugins:" <> elem(instance.key, 0),
      {:plugins, :node_down, instance.declaration.id}
    )

    %{instance | owner: nil, node: nil, status: :unavailable}
  end

  defp stop_owner(instance), do: instance

  defp put_instance(state, instance),
    do: %{state | instances: Map.put(state.instances, instance.key, instance)}

  ## Visibility and readiness

  defp visible(state, scope_keys) do
    project_ids =
      for {{scope, _id}, inst} <- state.instances,
          scope != @global,
          scope in scope_keys,
          do: inst.declaration.id

    state.instances
    |> Map.values()
    |> Enum.filter(fn %{key: {scope, id}} ->
      scope in scope_keys and (scope != @global or id not in project_ids)
    end)
    |> Enum.sort_by(fn inst -> {if(elem(inst.key, 0) == @global, do: 0, else: 1), inst.order} end)
  end

  defp build_snapshot(state, scope_keys) do
    instances = Enum.reject(visible(state, scope_keys), &(&1.status == :stopped))

    cond do
      Enum.any?(scope_keys, &(not Map.has_key?(state.scopes, &1))) ->
        {:error, unavailable("plugins loading for #{Enum.join(scope_keys, ", ")}")}

      inst = Enum.find(instances, &(&1.status == :installing)) ->
        {:error, unavailable("#{inst.declaration.id} is installing")}

      inst = Enum.find(instances, &(&1.status == :needs_install)) ->
        {:error, unavailable("#{inst.declaration.id} needs install")}

      inst = Enum.find(instances, &(&1.status != :ready and &1.install.manifest["hooks"] != [])) ->
        {:error, unavailable("#{inst.declaration.id} not ready (#{inst.status})")}

      true ->
        {:ok,
         %{
           scope_keys: scope_keys,
           safety: safety(state, scope_keys),
           hooks: Enum.flat_map(instances, &enabled_hooks/1)
         }
         |> Map.merge(visible_entries(instances, scope_keys))}
    end
  end

  defp visible_entries(instances, scope_keys) do
    scoped =
      for key <- Enum.sort_by(scope_keys, &(&1 == @global)),
          owner <- ["mcp", "a2a"],
          entry <- Yach.Tool.Registry.list_owned(key, owner),
          do: entry

    scoped = Enum.uniq_by(scoped, & &1.spec.name)

    %{
      tools: Yach.Tool.Registry.list() ++ Enum.flat_map(instances, &tool_entries/1) ++ scoped,
      commands: Yach.Command.Registry.list() ++ Enum.flat_map(instances, &command_entries/1)
    }
  end

  ## What a ready plugin contributes, derived from its installed manifest

  defp tool_entries(%{status: :ready, node: node, declaration: %{id: id}} = instance) do
    for tool <- instance.install.manifest["tools"] do
      %Yach.Tool.Entry{
        spec: Yach.Tool.normalize_spec!(tool),
        dispatch: {Call, :tool, [node, "tool:" <> tool["name"], id]}
      }
    end
  end

  defp tool_entries(_instance), do: []

  defp command_entries(%{status: :ready, node: node, declaration: %{id: id}} = instance) do
    for command <- instance.install.manifest["commands"] do
      %Yach.Command.Entry{
        name: command["name"],
        description: command["description"],
        dispatch: {Call, :command, [node, "command:" <> command["name"], id]}
      }
    end
  end

  defp command_entries(_instance), do: []

  defp enabled_hooks(%{status: :ready, declaration: %{disable_hooks: disabled}} = instance),
    do: instance |> refs("hooks", :hook_id) |> Enum.reject(&(&1.hook_id in disabled))

  defp enabled_hooks(_instance), do: []

  # Hook and listener refs share one shape; `id_key` names the id field.
  defp refs(%{node: node, declaration: %{id: id}, install: %{manifest: manifest}}, kind, id_key) do
    for entry <- manifest[kind] do
      %{
        id_key => entry["id"],
        plugin_id: id,
        event: entry["event"],
        timeout: entry["timeout"],
        node: node
      }
    end
  end

  defp safety(state, scope_keys) do
    project = Enum.find(scope_keys, &(&1 != @global))

    case project && state.scopes[project] do
      %{config: %{safety: safety}} -> safety
      _ -> get_in(state.scopes, [@global, :config, :safety]) != false
    end
  end

  defp unavailable(reason), do: %Yach.Error.Plugin.Unavailable{reason: reason}

  # Names must not collide with built-ins, reserved words, or any plugin some
  # session would see alongside this one: a global plugin is visible in every
  # project, a project plugin sees the globals and its own project. `a2a` and
  # `a2a__*` belong to the A2A tool and its per-agent call names whether or not
  # any agent is configured.
  defp check_names(state, %{key: {scope, id}, install: %{manifest: manifest}}) do
    builtin_tools = Enum.map(Yach.Tool.Registry.list(), & &1.spec.name)

    builtin_commands =
      Enum.map(Yach.Command.Registry.list(), & &1.name) ++ Yach.Command.Registry.reserved()

    others =
      for {{other_scope, other_id}, %{install: %{manifest: other}, status: status}} <-
            state.instances,
          other_id != id,
          status in [:ready, :booting],
          scope == @global or other_scope in [@global, scope],
          do: other

    mcp_tools =
      for {key, name} <-
            Registry.select(Yach.Tool.Registry, [
              {{{:"$1", "mcp", :"$2"}, :_, :_}, [], [{{:"$1", :"$2"}}]}
            ]),
          scope == @global or key in [@global, scope],
          do: name

    taken_tools = builtin_tools ++ mcp_tools ++ Enum.flat_map(others, &names(&1["tools"]))
    taken_commands = builtin_commands ++ Enum.flat_map(others, &names(&1["commands"]))

    case {Enum.filter(names(manifest["tools"]), &tool_taken?(&1, taken_tools)),
          Enum.filter(names(manifest["commands"]), &(&1 in taken_commands))} do
      {[], []} -> :ok
      {tools, []} -> {:error, "tool names already taken: #{Enum.join(tools, ", ")}"}
      {_, commands} -> {:error, "command names already taken: #{Enum.join(commands, ", ")}"}
    end
  end

  defp names(entries), do: Enum.map(entries, & &1["name"])

  defp tool_taken?(name, taken),
    do: name in taken or name == "a2a" or String.starts_with?(name, "a2a__")

  ## Helpers

  defp source(declaration), do: %{"dep" => inspect(declaration.dep)}
  defp now, do: System.monotonic_time(:millisecond)

  # Settings of every installed plugin, running or not. When a project and
  # the global scope install the same id, the project's manifest wins.
  defp plugin_schema(state) do
    for(
      {{_scope, id}, %{install: %{manifest: manifest}}} <- Enum.sort(state.instances, :desc),
      {:ok, rows} <- [Yach.Plugin.Settings.schema(id, manifest)],
      row <- rows,
      do: row
    )
    |> Enum.uniq_by(&elem(&1, 0))
  end

  defp publish(state) do
    Yach.Settings.put_plugin_schema(plugin_schema(state))

    for scope_key <- Map.keys(state.scopes) do
      Phoenix.PubSub.broadcast(Yach.PubSub, "plugins:" <> scope_key, {:plugins, :changed})
    end

    state
  end

  defp publish_down(state, instance) do
    telemetry(:down, instance)

    Phoenix.PubSub.broadcast(
      Yach.PubSub,
      "plugins:" <> elem(instance.key, 0),
      {:plugins, :node_down, instance.declaration.id}
    )

    state
  end

  defp telemetry(event, instance) do
    :telemetry.execute(
      [:yach, :plugin, :status],
      %{system_time: System.system_time()},
      %{
        event: event,
        plugin_id: instance.declaration.id,
        scope_key: elem(instance.key, 0),
        status: instance.status
      }
    )
  end
end
