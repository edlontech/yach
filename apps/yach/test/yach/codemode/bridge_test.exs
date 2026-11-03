defmodule Yach.Codemode.BridgeTest do
  use ExUnit.Case, async: true

  alias Yach.Codemode.Bridge

  defmodule Server do
    @moduledoc "Holds every nested call open until `:release`, reporting each arrival."
    use GenServer

    def start_link(test), do: GenServer.start_link(__MODULE__, test)

    @impl true
    def init(test), do: {:ok, %{test: test, held: []}}

    @impl true
    def handle_call({:nested_tool, _parent, name, _args}, from, state) do
      send(state.test, {:arrived, name})
      {:noreply, %{state | held: [from | state.held]}}
    end

    @impl true
    def handle_info(:release, state) do
      for from <- state.held, do: GenServer.reply(from, {:ok, "done"})
      {:noreply, %{state | held: []}}
    end
  end

  test "many/2 runs at most one call per scheduler at a time" do
    {:ok, server} = Server.start_link(self())
    token = "bridge-#{System.unique_integer([:positive])}"
    deadline = System.monotonic_time(:millisecond) + 5_000

    {:ok, _} =
      Registry.register(Yach.Codemode.Registry, token, %{
        server: server,
        parent_id: "p",
        deadline_ms: deadline
      })

    cap = System.schedulers_online()
    calls = for i <- 1..(cap + 3), do: {"t#{i}", %{}}
    task = Task.async(fn -> Bridge.many(token, calls) end)

    for _ <- 1..cap, do: assert_receive({:arrived, _})
    refute_receive {:arrived, _}, 200

    send(server, :release)
    for _ <- 1..3, do: assert_receive({:arrived, _})
    send(server, :release)
    assert Task.await(task) == List.duplicate({:ok, "done"}, cap + 3)
  end
end
