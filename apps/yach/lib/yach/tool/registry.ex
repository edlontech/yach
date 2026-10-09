defmodule Yach.Tool.Registry do
  @moduledoc """
  Resolves model tool names to `Yach.Tool.Entry` values without creating atoms.

  Backed by an Elixir `Registry` with unique keys. Built-ins register under
  their plain `name`; plugin node owners register under
  `{scope_key, plugin_id, name}` so a session sees only the global entries plus
  those of its own trusted project. Every entry is owned by the process that
  registered it and disappears when that process exits, so a crashed provider
  never leaves stale tools behind. The runtime only ever sees entries; it
  never calls a provider module it knows by name.

  Name collisions across scopes or plugins are not detected here; the plugin
  catalog checks them before activating a node.
  """

  alias Yach.Tool.Entry

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    Registry.child_spec(keys: :unique, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Registers a built-in `entry` under the calling process. Fails when the name is taken."
  @spec register(Entry.t(), Registry.registry()) ::
          :ok | {:error, {:duplicate_name, String.t()} | {:invalid_spec, String.t()}}
  def register(%Entry{} = entry, registry \\ __MODULE__), do: put(registry, entry, & &1)

  @doc "Registers `entry` for one scope and plugin under the calling process."
  @spec register_scoped(Entry.t(), String.t(), String.t(), Registry.registry()) ::
          :ok | {:error, {:duplicate_name, String.t()} | {:invalid_spec, String.t()}}
  def register_scoped(%Entry{} = entry, scope_key, plugin_id, registry \\ __MODULE__),
    do: put(registry, entry, &{scope_key, plugin_id, &1})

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

  @spec lookup(String.t(), Registry.registry()) :: {:ok, Entry.t()} | :error
  def lookup(name, registry \\ __MODULE__) do
    case Registry.lookup(registry, name) do
      [{_pid, entry}] -> {:ok, entry}
      [] -> :error
    end
  end

  @doc "Finds `name` among built-ins, then among the given scopes in order."
  @spec lookup_visible(String.t(), [String.t()], Registry.registry()) :: {:ok, Entry.t()} | :error
  def lookup_visible(name, scope_keys, registry \\ __MODULE__) do
    with :error <- lookup(name, registry) do
      Enum.find_value(scope_keys, :error, &scoped_lookup(registry, &1, name))
    end
  end

  defp scoped_lookup(registry, scope_key, name) do
    case Registry.select(registry, [{{{scope_key, :_, name}, :_, :"$1"}, [], [:"$1"]}]) do
      [entry | _] -> {:ok, entry}
      [] -> nil
    end
  end

  @doc "Built-in entries only."
  @spec list(Registry.registry()) :: [Entry.t()]
  def list(registry \\ __MODULE__) do
    Registry.select(registry, [{{:"$1", :_, :"$2"}, [{:is_binary, :"$1"}], [:"$2"]}])
  end

  @doc "The entries one plugin instance registered under `scope_key`."
  @spec list_owned(String.t(), String.t(), Registry.registry()) :: [Entry.t()]
  def list_owned(scope_key, plugin_id, registry \\ __MODULE__),
    do: Registry.select(registry, [{{{scope_key, plugin_id, :_}, :_, :"$1"}, [], [:"$1"]}])

  @doc "Built-in entries followed by the scoped entries visible to `scope_keys`."
  @spec list_visible([String.t()], Registry.registry()) :: [Entry.t()]
  def list_visible(scope_keys, registry \\ __MODULE__) do
    list(registry) ++
      Enum.flat_map(scope_keys, fn scope_key ->
        Registry.select(registry, [{{{scope_key, :_, :_}, :_, :"$1"}, [], [:"$1"]}])
      end)
  end
end
