defmodule Yach.Commands do
  @moduledoc """
  Owns the registrations of the built-in commands.

  Every module in the `:yach` application implementing `Yach.Command` is
  registered with `Yach.Command.Registry` when this process starts, the same way
  `Yach.Tools` registers built-in tools. The entries live as long as this
  process, which is the contract a plugin node proxy follows for the commands
  it provides.
  """
  use GenServer

  alias Yach.Command.Entry
  alias Yach.Command.Registry

  @doc "Starts the built-in command registration process, registered under its module name."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Lists the modules in the `:yach` application implementing `Yach.Command`."
  @spec builtins() :: [module()]
  def builtins do
    {:ok, modules} = :application.get_key(:yach, :modules)
    modules |> Enum.filter(&command?/1) |> Enum.sort()
  end

  @impl true
  def init(_opts) do
    Enum.find_value(builtins(), {:ok, nil}, fn module ->
      case Registry.register(Entry.from_module(module)) do
        :ok -> nil
        {:error, reason} -> {:stop, reason}
      end
    end)
  end

  defp command?(module) do
    Code.ensure_loaded?(module) and
      Yach.Command in List.flatten(
        Keyword.get_values(module.module_info(:attributes), :behaviour)
      )
  end
end
