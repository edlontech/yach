defmodule Yach.Command.Registry do
  @moduledoc """
  Resolves typed command names to `Yach.Command.Entry` values without creating
  atoms.

  Backed by an Elixir `Registry` with unique keys. Built-ins register under
  their plain `name`; plugin node owners register under
  `{scope_key, plugin_id, name}` so a session sees only the global entries plus
  those of its own trusted project. Every entry is owned by the process that
  registered it and disappears when that process exits. The client-local words
  in `reserved/0` can never be registered because the TUI handles them before
  the runtime sees them.
  """

  alias Yach.Command.Entry

  @reserved ~w(new resume fork models quit help)

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    Registry.child_spec(keys: :unique, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Command words owned by the client; `YachTui.Commands` must agree."
  @spec reserved() :: [String.t()]
  def reserved, do: @reserved

  @doc """
  Registers a built-in `entry` under the calling process.

  Fails when the name is taken, reserved, or when it is empty, starts with a
  slash, or contains whitespace, since no client could route a typed word to it.
  """
  @spec register(Entry.t(), Registry.registry()) ::
          :ok
          | {:error,
             {:duplicate_name, String.t()}
             | {:invalid_name, String.t()}
             | {:reserved_name, String.t()}}
  def register(%Entry{name: name} = entry, registry \\ __MODULE__), do: put(registry, name, entry)

  @doc "Registers `entry` for one scope and plugin under the calling process."
  @spec register_scoped(Entry.t(), String.t(), String.t(), Registry.registry()) ::
          :ok
          | {:error,
             {:duplicate_name, String.t()}
             | {:invalid_name, String.t()}
             | {:reserved_name, String.t()}}
  def register_scoped(%Entry{name: name} = entry, scope_key, plugin_id, registry \\ __MODULE__),
    do: put(registry, {scope_key, plugin_id, name}, entry)

  defp put(registry, key, %Entry{name: name} = entry) do
    cond do
      name in @reserved ->
        {:error, {:reserved_name, name}}

      not (name =~ ~r/\A[^\/\s]\S*\z/u) ->
        {:error, {:invalid_name, name}}

      true ->
        case Registry.register(registry, key, entry) do
          {:ok, _owner} -> :ok
          {:error, {:already_registered, _pid}} -> {:error, {:duplicate_name, name}}
        end
    end
  end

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
