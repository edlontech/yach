defmodule Yach.Tools do
  @moduledoc """
  Owns the registrations of the built-in tools.

  Every module in the `:yach` application implementing `Yach.Tool` is registered
  with `Yach.Tool.Registry` when this process starts, the same way Mix discovers
  tasks. The entries live as long as this process, which is the same contract a
  plugin node proxy or an MCP client follows for the tools it provides.
  """
  use GenServer

  alias Yach.Tool.Entry
  alias Yach.Tool.Registry

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Lists the modules in the `:yach` application implementing `Yach.Tool`,
  except `Yach.Tools.MCP`, which `Yach.MCP.Catalog` registers per scope.
  """
  @spec builtins() :: [module()]
  def builtins do
    {:ok, modules} = :application.get_key(:yach, :modules)
    modules |> Enum.filter(&tool?/1) |> List.delete(Yach.Tools.MCP) |> Enum.sort()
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

  defp tool?(module) do
    Code.ensure_loaded?(module) and
      Yach.Tool in List.flatten(Keyword.get_values(module.module_info(:attributes), :behaviour))
  end
end
