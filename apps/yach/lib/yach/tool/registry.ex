defmodule Yach.Tool.Registry do
  @moduledoc "Registers tool implementations and resolves model tool names without creating atoms."
  use GenServer

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, Keyword.get(opts, :tools, []),
      name: Keyword.get(opts, :name, __MODULE__)
    )
  end

  @spec register(module(), GenServer.server()) :: :ok | {:error, {:duplicate_name, String.t()}}
  def register(module, server \\ __MODULE__), do: GenServer.call(server, {:register, module})

  @spec lookup(String.t(), GenServer.server()) :: {:ok, module()} | :error
  def lookup(name, server \\ __MODULE__), do: GenServer.call(server, {:lookup, name})

  @spec list(GenServer.server()) :: [module()]
  def list(server \\ __MODULE__), do: GenServer.call(server, :list)

  @impl true
  def init(tools) do
    Enum.reduce_while(tools, {:ok, %{}}, fn module, {:ok, registered} ->
      name = module.spec().name

      if Map.has_key?(registered, name) do
        {:halt, {:stop, {:duplicate_name, name}}}
      else
        {:cont, {:ok, Map.put(registered, name, module)}}
      end
    end)
  end

  @impl true
  def handle_call({:register, module}, _from, tools) do
    name = module.spec().name

    if Map.has_key?(tools, name) do
      {:reply, {:error, {:duplicate_name, name}}, tools}
    else
      {:reply, :ok, Map.put(tools, name, module)}
    end
  end

  def handle_call({:lookup, name}, _from, tools) do
    {:reply, Map.fetch(tools, name), tools}
  end

  def handle_call(:list, _from, tools), do: {:reply, Map.values(tools), tools}
end
