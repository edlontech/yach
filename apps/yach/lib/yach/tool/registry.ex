defmodule Yach.Tool.Registry do
  @moduledoc """
  Resolves model tool names to `Yach.Tool.Entry` values without creating atoms.

  Backed by an Elixir `Registry` with unique keys. Built-ins register under
  their plain `name`; the MCP catalog registers under
  `{scope_key, "mcp", name}` so a session sees only the global entries plus
  those of its own trusted project. Every entry is owned by the process that
  registered it and disappears when that process exits, so a crashed provider
  never leaves stale tools behind. The runtime only ever sees entries; it
  never calls a provider module it knows by name. Plugin tools are not
  registered here: `Yach.Plugins` derives them from the installed manifests.

  Name collisions across scopes are not detected here; the plugin catalog
  checks plugin names against these entries before booting a node.
  """

  alias Yach.Tool.Entry

  @doc "Returns the unique-key tool registry child specification, using `:name` when supplied."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    Registry.child_spec(keys: :unique, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Registers a built-in `entry` under the calling process. Fails when the name is taken."
  @spec register(Entry.t(), Registry.registry()) ::
          :ok | {:error, {:duplicate_name, String.t()} | {:invalid_spec, String.t()}}
  def register(%Entry{} = entry, registry \\ __MODULE__), do: put(registry, entry, & &1)

  @doc "Registers `entry` for one scope and owner under the calling process."
  @spec register_scoped(Entry.t(), String.t(), String.t(), Registry.registry()) ::
          :ok | {:error, {:duplicate_name, String.t()} | {:invalid_spec, String.t()}}
  def register_scoped(%Entry{} = entry, scope_key, owner, registry \\ __MODULE__),
    do: put(registry, entry, &{scope_key, owner, &1})

  defp put(registry, %Entry{spec: spec} = entry, key) do
    with {:ok, spec} <- Yach.Tool.normalize_spec(spec),
         {:ok, _owner} <- Registry.register(registry, key.(spec.name), %{entry | spec: spec}) do
      :ok
    else
      {:error, {:already_registered, _pid}} -> {:error, {:duplicate_name, name(spec)}}
      {:error, message} when is_binary(message) -> {:error, {:invalid_spec, message}}
    end
  end

  defp name(spec), do: Map.get(spec, :name) || Map.get(spec, "name")

  @doc "Removes the built-in entry `name` registered by the calling process."
  @spec unregister(String.t(), Registry.registry()) :: :ok
  def unregister(name, registry \\ __MODULE__), do: Registry.unregister(registry, name)

  @doc "Finds a built-in entry by name."
  @spec lookup(String.t(), Registry.registry()) :: {:ok, Entry.t()} | :error
  def lookup(name, registry \\ __MODULE__) do
    case Registry.lookup(registry, name) do
      [{_pid, entry}] -> {:ok, entry}
      [] -> :error
    end
  end

  @doc "Built-in entries only."
  @spec list(Registry.registry()) :: [Entry.t()]
  def list(registry \\ __MODULE__) do
    Registry.select(registry, [{{:"$1", :_, :"$2"}, [{:is_binary, :"$1"}], [:"$2"]}])
  end

  @doc "The entries `owner` registered under `scope_key`."
  @spec list_owned(String.t(), String.t(), Registry.registry()) :: [Entry.t()]
  def list_owned(scope_key, owner, registry \\ __MODULE__),
    do: Registry.select(registry, [{{{scope_key, owner, :_}, :_, :"$1"}, [], [:"$1"]}])
end
