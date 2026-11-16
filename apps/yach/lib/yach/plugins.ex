defmodule Yach.Plugins do
  @moduledoc """
  Tracks expected plugin manifests, instance readiness and routing.

  One instance exists per declaration per scope (`"global"` or
  `"project:<root>"`). An instance with a matching installation row gets a
  `Yach.Plugin.Node` owner; without one it is `:needs_install`. Readiness is
  one predicate per session scope list: every declaration installed and
  every plugin that declares a hook `:ready`, otherwise tools and model
  requests fail closed while commands and diagnostics keep working.
  Listeners never gate readiness: `listeners/1` returns those of ready
  plugins only.

  Configuration and installation rows are read in the caller of `reload/1`,
  never inside this server, which keeps every handler in memory;
  builds run in the caller of `install/2` and `update/3`. Owners are stopped
  from a task so a slow bootstrap never blocks the catalog, and every message
  from an owner carries its pid so a stale message cannot touch a newer owner.
  Status changes are published on `topic/1` as `{:plugins, :changed}` and
  stopped or lost nodes as `{:plugins, :node_down, plugin_id}`.
  """
  use GenServer

  alias Yach.MCP.Catalog
  alias Yach.Plugin.Build
  alias Yach.Plugin.Config
  alias Yach.ProjectTrust
  alias Yach.Store

  @global "global"
  @max_attempts 3
  @attempt_window_ms 10_000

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
    result
  end

  defp reload_plugins(cwd) do
    project_key = ProjectTrust.scope_key(cwd)

    with home when is_binary(home) <- call(:home, {:error, :catalog_unavailable}),
         {:ok, global} <- Config.load(Path.join([home, ".yach", "plugins.exs"]), []),
         {:ok, project} <- project_config(cwd) do
      scopes = [{@global, %{root: nil, config: global}}]

      scopes =
        if project, do: scopes ++ [{project_key, %{root: cwd, config: project}}], else: scopes

      rows = Store.list_plugin_installs(Enum.map(scopes, &elem(&1, 0)))
      call({:apply, project_key, scopes, rows}, {:error, :catalog_unavailable})
    end
  end

  defp project_config(cwd) do
    if ProjectTrust.trusted?(cwd),
      do: Config.load(Path.join([cwd, ".yach", "plugins.exs"]), []),
      else: {:ok, nil}
  end

  @doc "The scope keys a session at `cwd` sees."
  @spec scope_keys(Path.t()) :: [String.t()]
  def scope_keys(cwd) do
    if ProjectTrust.trusted?(cwd), do: [@global, ProjectTrust.scope_key(cwd)], else: [@global]
  end

  @doc "The effective hooks, tools and commands for an action in `cwd`, or why policy is unavailable."
  @spec snapshot(Path.t()) ::
          {:ok, snapshot()} | {:error, Yach.Error.Plugin.Unavailable.t()}
  def snapshot(cwd),
    do: call({:snapshot, scope_keys(cwd)}, {:error, unavailable("plugin catalog unavailable")})

  @doc """
  Built-in tools and commands followed by those of the plugins visible from
  `cwd`, in effective order. A project declaration hides the global plugin
  with the same id, so its entries are not listed. MCP tools come last,
  project scope first and one per name, since the `mcp` proxy is registered
  in every scope that declares a server.
  """
  @spec entries(Path.t()) :: %{tools: [Yach.Tool.Entry.t()], commands: [Yach.Command.Entry.t()]}
  def entries(cwd) do
    call({:entries, scope_keys(cwd)}, %{
      tools: Yach.Tool.Registry.list(),
      commands: Yach.Command.Registry.list()
    })
  end

  @doc "Lists plugins visible from `cwd` with their scope, status and failure reason; returns `[]` when the catalog is unavailable."
  @spec list(Path.t()) :: [
          %{id: String.t(), scope: :global | :project, status: atom(), reason: String.t() | nil}
        ]
  def list(cwd), do: call({:list, scope_keys(cwd)}, [])

  @doc "Skill directories of ready plugins visible from `cwd`, in effective order."
  @spec skill_dirs(Path.t()) :: [{String.t(), Path.t()}]
  def skill_dirs(cwd), do: call({:skill_dirs, scope_keys(cwd)}, [])

  @doc "Agent directories of ready plugins visible from `cwd`, in effective order."
  @spec agent_dirs(Path.t()) :: [{String.t(), Path.t()}]
  def agent_dirs(cwd), do: call({:agent_dirs, scope_keys(cwd)}, [])

  @doc "Listeners of ready plugins visible from `cwd`, in effective order."
  @spec listeners(Path.t()) :: [listener_ref()]
  def listeners(cwd), do: call({:listeners, scope_keys(cwd)}, [])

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
      pending = GenServer.call(__MODULE__, {:visible, scope_keys(cwd), nil, :needs_install})

      build(cwd, pending, opts)
    end
  end

  @doc "Re-resolves and rebuilds one plugin visible from `cwd`, then reloads."
  @spec update(Path.t(), String.t(), keyword()) ::
          {:ok, [{String.t(), :ok | {:error, term()}}]} | {:error, term()}
  def update(cwd, id, opts) do
    with :ok <- reload(cwd) do
      targets = GenServer.call(__MODULE__, {:visible, scope_keys(cwd), [id], nil})
      build(cwd, targets, opts)
    end
  end

  defp build(cwd, instances, opts) do
    home = GenServer.call(__MODULE__, :home)
    builder = Keyword.get(opts, :build, &Build.run/2)

    results =
      for instance <- instances do
        build_opts = Keyword.take(opts, [:into]) ++ [home: home]

        result =
          with {:ok, built} <- builder.(instance.declaration, build_opts),
               {:ok, _row} <- Store.upsert_plugin_install(row(instance, built)) do
            :ok
          end

        {instance.declaration.id, result}
      end

    with :ok <- reload(cwd), do: {:ok, results}
  end

  defp row(instance, built) do
    %{
      scope_key: elem(instance.key, 0),
      plugin_id: instance.declaration.id,
      source: source(instance.declaration),
      artifact_digest: built.digest,
      manifest: built.manifest,
      yach_version: yach_version()
    }
  end

  @doc "Restarts an installed plugin visible from `cwd`, clearing its retry history; returns `:ok` or an error if it cannot be restarted."
  @spec restart(Path.t(), String.t()) ::
          :ok | {:error, :unknown_plugin | :needs_install | :catalog_unavailable}
  def restart(cwd, id), do: call({:restart, scope_keys(cwd), id}, {:error, :catalog_unavailable})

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

  def handle_call({:apply, project_key, scopes, rows}, _from, state) do
    scopes =
      Enum.reduce(scopes, Map.delete(state.scopes, project_key), fn {key, scope}, acc ->
        Map.put(acc, key, Map.put(scope, :rows, Enum.filter(rows, &(&1.scope_key == key))))
      end)

    {:reply, :ok, reconcile(%{state | scopes: scopes})}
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
          reason: instance.reason
        }
      end

    {:reply, list, state}
  end

  def handle_call({:listeners, scope_keys}, _from, state) do
    listeners =
      for %{status: :ready, listeners: listeners} <- visible(state, scope_keys),
          listener <- listeners,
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
          {_agent, index} <- Enum.with_index(Map.get(install.manifest, "agents", [])),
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

  def handle_call({:restart, scope_keys, id}, _from, state) do
    case Enum.find(visible(state, scope_keys), &(&1.declaration.id == id)) do
      nil ->
        {:reply, {:error, :unknown_plugin}, state}

      %{install: nil} ->
        {:reply, {:error, :needs_install}, state}

      instance ->
        {:reply, :ok, instance |> stop_owner() |> Map.put(:attempts, []) |> start(state)}
    end
  end

  def handle_call({:check_names, key, {tools, commands}}, _from, state) do
    {:reply, check_names(state, key, tools, commands), state}
  end

  @impl true
  def handle_cast({:node_ready, key, owner, node, hooks, listeners}, state) do
    from_owner(state, key, owner, fn instance ->
      telemetry(:register, instance)
      ready = %{status: :ready, reason: nil, node: node, hooks: hooks, listeners: listeners}
      publish(put_instance(state, Map.merge(instance, ready)))
    end)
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
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    case Enum.find(state.instances, fn {_key, inst} -> inst.owner == pid end) do
      {_key, instance} ->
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
    matching = row && row.source == source(declaration) && row.yach_version == yach_version()

    cond do
      matching && unchanged?(instance, declaration, row) ->
        put_instance(state, instance)

      matching ->
        instance |> stop_owner() |> Map.merge(%{install: row, attempts: []}) |> start(state)

      true ->
        instance = stop_owner(instance)
        reason = needs_install_reason(row, declaration)
        put_instance(state, %{instance | install: nil, status: :needs_install, reason: reason})
    end
  end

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
          hooks: [],
          listeners: [],
          attempts: []
        }
    end
  end

  defp unchanged?(%{install: install, declaration: current}, declaration, row) do
    install != nil and install.artifact_digest == row.artifact_digest and current == declaration
  end

  defp needs_install_reason(nil, _declaration), do: "not installed"

  defp needs_install_reason(row, declaration) do
    if row.source != source(declaration),
      do: "declaration changed; reinstall",
      else: "built for Yach #{row.yach_version}; reinstall"
  end

  # NOTE: every start gets a fresh node number. Owners are stopped
  # asynchronously, so reusing the old name could collide with a peer that is
  # still shutting down.
  defp start(instance, state) do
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

    instance = %{
      instance
      | status: :booting,
        reason: nil,
        owner: owner,
        node: nil,
        hooks: [],
        listeners: []
    }

    telemetry(:boot, instance)
    put_instance(state, instance)
  end

  defp retry(state, instance) do
    now = System.monotonic_time(:millisecond)
    attempts = [now | Enum.filter(instance.attempts, &(now - &1 < @attempt_window_ms))]
    instance = %{instance | attempts: attempts, owner: nil, node: nil, hooks: [], listeners: []}

    if length(attempts) < @max_attempts do
      telemetry(:restart, instance)
      instance |> start(state) |> publish()
    else
      reason =
        "#{instance.reason} (#{@max_attempts} attempts in #{div(@attempt_window_ms, 1000)} s)"

      failed = %{instance | status: :failed, reason: reason}
      telemetry(:failed, failed)
      publish(put_instance(state, failed))
    end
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

    %{instance | owner: nil, node: nil, hooks: [], listeners: [], status: :unavailable}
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
    instances = visible(state, scope_keys)

    cond do
      Enum.any?(scope_keys, &(not Map.has_key?(state.scopes, &1))) ->
        {:error, unavailable("plugins loading for #{Enum.join(scope_keys, ", ")}")}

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
    mcp =
      scope_keys
      |> Enum.sort_by(&(&1 == @global))
      |> Enum.flat_map(&Yach.Tool.Registry.list_owned(&1, "mcp"))
      |> Enum.uniq_by(& &1.spec.name)

    %{
      tools:
        Yach.Tool.Registry.list() ++ owned(instances, &Yach.Tool.Registry.list_owned/2) ++ mcp,
      commands:
        Yach.Command.Registry.list() ++ owned(instances, &Yach.Command.Registry.list_owned/2)
    }
  end

  defp owned(instances, list_owned),
    do: Enum.flat_map(instances, fn %{key: {scope, id}} -> list_owned.(scope, id) end)

  defp enabled_hooks(%{hooks: hooks, declaration: %{disable_hooks: disabled}}),
    do: Enum.reject(hooks, &(&1.hook_id in disabled))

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
  # project, a project plugin sees the globals and its own project.
  defp check_names(state, {scope, id}, tools, commands) do
    builtin_tools = Enum.map(Yach.Tool.Registry.list(), & &1.spec.name)

    builtin_commands =
      Enum.map(Yach.Command.Registry.list(), & &1.name) ++ Yach.Command.Registry.reserved()

    others =
      for {{other_scope, other_id}, %{install: %{manifest: manifest}, status: status}} <-
            state.instances,
          other_id != id,
          status in [:ready, :booting],
          scope == @global or other_scope in [@global, scope],
          do: manifest

    mcp_tools =
      for {key, name} <-
            Registry.select(Yach.Tool.Registry, [
              {{{:"$1", "mcp", :"$2"}, :_, :_}, [], [{{:"$1", :"$2"}}]}
            ]),
          scope == @global or key in [@global, scope],
          do: name

    taken_tools =
      builtin_tools ++
        mcp_tools ++ Enum.flat_map(others, &Enum.map(&1["tools"], fn t -> t["name"] end))

    taken_commands =
      builtin_commands ++ Enum.flat_map(others, &Enum.map(&1["commands"], fn c -> c["name"] end))

    case {Enum.filter(tools, &(&1 in taken_tools)),
          Enum.filter(commands, &(&1 in taken_commands))} do
      {[], []} -> :ok
      {tools, []} -> {:error, "tool names already taken: #{Enum.join(tools, ", ")}"}
      {_, commands} -> {:error, "command names already taken: #{Enum.join(commands, ", ")}"}
    end
  end

  ## Helpers

  defp source(declaration), do: %{"dep" => inspect(declaration.dep)}
  defp yach_version, do: :yach |> Application.spec(:vsn) |> to_string()

  defp publish(state) do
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
