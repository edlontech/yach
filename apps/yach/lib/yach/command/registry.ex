defmodule Yach.Command.Registry do
  @moduledoc """
  Resolves typed command names to the built-in `Yach.Command.Entry` values
  without creating atoms.

  Backed by an Elixir `Registry` with unique keys. Every entry is owned by the
  process that registered it and disappears when that process exits. Plugin
  commands are not registered here: `Yach.Plugins` derives them from the
  installed manifests. The client-local words in `reserved/0` can never be
  registered because the TUI handles them before the runtime sees them.
  """

  alias Yach.Command.Entry

  @reserved ~w(new sessions resume fork models skills usage settings thinking agents agents-view jobs panels diff login logout quit help)

  @doc "Returns the unique-key command registry child specification, using `:name` when supplied."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    Registry.child_spec(keys: :unique, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Command words owned by the client; `YachTui.Commands` must agree."
  @spec reserved() :: [String.t()]
  def reserved, do: @reserved

  @doc """
  Registers `entry` under the calling process.

  Fails when the name is taken, reserved, or when it is empty, contains a
  slash, or contains whitespace, since no client could route a typed word to it.
  """
  @spec register(Entry.t(), Registry.registry()) ::
          :ok
          | {:error,
             {:duplicate_name, String.t()}
             | {:invalid_name, String.t()}
             | {:reserved_name, String.t()}}
  def register(%Entry{name: name} = entry, registry \\ __MODULE__) do
    cond do
      name in @reserved ->
        {:error, {:reserved_name, name}}

      not (name =~ ~r/\A[^\/\s]+\z/u) ->
        {:error, {:invalid_name, name}}

      true ->
        case Registry.register(registry, name, entry) do
          {:ok, _owner} -> :ok
          {:error, {:already_registered, _pid}} -> {:error, {:duplicate_name, name}}
        end
    end
  end

  @doc "Finds a built-in entry by name."
  @spec lookup(String.t(), Registry.registry()) :: {:ok, Entry.t()} | :error
  def lookup(name, registry \\ __MODULE__) do
    case Registry.lookup(registry, name) do
      [{_pid, entry}] -> {:ok, entry}
      [] -> :error
    end
  end

  @doc "Every registered entry."
  @spec list(Registry.registry()) :: [Entry.t()]
  def list(registry \\ __MODULE__),
    do: Registry.select(registry, [{{:_, :_, :"$1"}, [], [:"$1"]}])
end
