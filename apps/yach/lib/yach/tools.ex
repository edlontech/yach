defmodule Yach.Tools do
  @moduledoc """
  Owns the registrations of the built-in tools.

  Every module in the `:yach` application implementing `Yach.Tool` is registered
  with `Yach.Tool.Registry` when this process starts, the same way Mix discovers
  tasks. The entries live as long as this process, which is the same contract a
  plugin node proxy or an MCP client follows for the tools it provides.

  `Yach.Tools.Codemode` is registered at startup only when the
  `tools.codemode` setting is on; `set_codemode/1` changes the registration at
  runtime when `Yach.Settings` applies a change from `/settings` or `/codemode`.
  Sessions with access to the tool see the change on their next request.
  """
  use GenServer

  alias Yach.Tool.Entry
  alias Yach.Tool.Registry

  @codemode Yach.Tools.Codemode

  @doc "Starts the built-in tool registration process, registered under its module name."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Lists the modules in the `:yach` application implementing `Yach.Tool` that
  are always registered: not `Yach.Tools.MCP` or `Yach.Tools.A2A`, which
  `Yach.MCP.Catalog` and `Yach.A2A.Directory` register per scope, nor
  `Yach.Tools.Codemode`, which `set_codemode/1` controls.
  """
  @spec builtins() :: [module()]
  def builtins do
    {:ok, modules} = :application.get_key(:yach, :modules)

    modules
    |> Enum.filter(&tool?/1)
    |> Kernel.--([Yach.Tools.MCP, Yach.Tools.A2A, @codemode])
    |> Enum.sort()
  end

  @doc "Whether the codemode tool is currently registered."
  @spec codemode?() :: boolean()
  def codemode?, do: match?({:ok, _}, Registry.lookup("codemode"))

  @doc "Registers or unregisters the codemode tool for every session, until restart."
  @spec set_codemode(boolean()) :: :ok | {:error, term()}
  def set_codemode(enabled?) when is_boolean(enabled?),
    do: GenServer.call(__MODULE__, {:codemode, enabled?})

  @impl true
  def init(_opts) do
    modules =
      if Yach.Settings.get("tools.codemode"), do: [@codemode | builtins()], else: builtins()

    Enum.find_value(modules, {:ok, nil}, fn module ->
      case Registry.register(Entry.from_module(module)) do
        :ok -> nil
        {:error, reason} -> {:stop, reason}
      end
    end)
  end

  @impl true
  def handle_call({:codemode, enabled?}, _from, state) do
    result =
      case {enabled?, codemode?()} do
        {true, false} -> Registry.register(Entry.from_module(@codemode))
        {false, true} -> Registry.unregister("codemode")
        _same -> :ok
      end

    {:reply, result, state}
  end

  defp tool?(module) do
    Code.ensure_loaded?(module) and
      Yach.Tool in List.flatten(Keyword.get_values(module.module_info(:attributes), :behaviour))
  end
end
