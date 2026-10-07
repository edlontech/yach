defmodule Yach.Command.Registry do
  @moduledoc """
  Resolves typed command names to `Yach.Command.Entry` values without creating
  atoms.

  Backed by an Elixir `Registry` with unique string keys. A command is registered
  by the process that provides it (the built-in owner, later a plugin node proxy)
  and is removed automatically when that process exits, so a crashed provider
  never leaves stale commands behind. The runtime only ever sees entries; it
  never calls a provider module it knows by name.
  """

  alias Yach.Command.Entry

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    Registry.child_spec(keys: :unique, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Registers `entry` under the calling process.

  Fails when the name is taken, or when it is empty, starts with a slash, or
  contains whitespace, since no client could route a typed word to it.
  """
  @spec register(Entry.t(), Registry.registry()) ::
          :ok | {:error, {:duplicate_name, String.t()} | {:invalid_name, String.t()}}
  def register(%Entry{name: name} = entry, registry \\ __MODULE__) do
    if name =~ ~r/\A[^\/\s]\S*\z/u do
      case Registry.register(registry, name, entry) do
        {:ok, _owner} -> :ok
        {:error, {:already_registered, _pid}} -> {:error, {:duplicate_name, name}}
      end
    else
      {:error, {:invalid_name, name}}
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
