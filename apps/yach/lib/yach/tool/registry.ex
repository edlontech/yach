defmodule Yach.Tool.Registry do
  @moduledoc """
  Resolves model tool names to `Yach.Tool.Entry` values without creating atoms.

  Backed by an Elixir `Registry` with unique string keys. A tool is registered by
  the process that provides it (the built-in owner, a plugin node proxy, an MCP
  client) and is removed automatically when that process exits, so a crashed
  provider never leaves stale tools behind. The runtime only ever sees entries;
  it never calls a provider module it knows by name.
  """

  alias Yach.Tool.Entry

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    Registry.child_spec(keys: :unique, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Registers `entry` under the calling process. Fails when the name is taken."
  @spec register(Entry.t(), Registry.registry()) ::
          :ok | {:error, {:duplicate_name, String.t()}}
  def register(%Entry{spec: %{name: name}} = entry, registry \\ __MODULE__) do
    case Registry.register(registry, name, entry) do
      {:ok, _owner} -> :ok
      {:error, {:already_registered, _pid}} -> {:error, {:duplicate_name, name}}
    end
  end

  @spec lookup(String.t(), Registry.registry()) :: {:ok, Entry.t()} | :error
  def lookup(name, registry \\ __MODULE__) do
    case Registry.lookup(registry, name) do
      [{_pid, entry}] -> {:ok, entry}
      [] -> :error
    end
  end

  @spec list(Registry.registry()) :: [Entry.t()]
  def list(registry \\ __MODULE__) do
    Registry.select(registry, [{{:_, :_, :"$1"}, [], [:"$1"]}])
  end
end
