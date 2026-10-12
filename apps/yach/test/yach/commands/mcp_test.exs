defmodule Yach.Commands.MCPTest do
  use Yach.DataCase, async: false
  use Yach.MCPCase

  @moduletag :tmp_dir

  alias Yach.Commands.MCP

  defmodule StubServer do
    @moduledoc "Reports notify calls to the test."
    use GenServer

    def start_link(owner), do: GenServer.start_link(__MODULE__, owner)

    @impl true
    def init(owner), do: {:ok, owner}

    @impl true
    def handle_call({:ui, :notify, text}, _from, owner) do
      send(owner, {:notify, text})
      {:reply, :ok, owner}
    end
  end

  setup %{tmp_dir: tmp} do
    home = Path.join(tmp, "home")
    File.mkdir_p!(home)
    start_catalog!(home)
    {:ok, server} = StubServer.start_link(self())
    %{home: home, context: %{cwd: tmp, server: server, source: "core"}}
  end

  defp fake(opts),
    do:
      ~s|fake: [transport: {:stdio, command: "elixir", args: #{inspect([fake_script()])}}#{opts}]|

  defp run(args, context) do
    :ok = MCP.call(args, context)
    assert_receive {:notify, text}
    text
  end

  test "with nothing declared it says so", %{context: context} do
    assert run("", context) == "no MCP servers declared"
  end

  test "lists each server with its status, tool count and warnings", %{
    home: home,
    context: context
  } do
    write_mcp_exs(home, fake(~s|, direct_tools: ["missing"]|))
    :ok = Yach.MCP.Catalog.reload(context.cwd)

    await(fn ->
      match?([%{tool_count: 8, status: :stopped}], Yach.MCP.Catalog.servers(["global"]))
    end)

    assert run("", context) ==
             "fake (global): stopped, 8 tools\n  warning: fake: direct tool missing is not in the catalog"
  end

  test "reconnect restarts a known server and reports an unknown one", %{
    home: home,
    context: context
  } do
    write_mcp_exs(home, fake(", lifecycle: :keep_alive"))
    :ok = Yach.MCP.Catalog.reload(context.cwd)
    await(fn -> match?([%{status: :ready}], Yach.MCP.Catalog.servers(["global"])) end)
    forward_telemetry([[:yach, :mcp, :server, :stop]])

    assert run("reconnect fake", context) == "reconnect fake: ok"
    assert_receive {:telemetry, _, %{reason: :reconnect}}, 1_000
    assert run("reconnect nope", context) == "reconnect nope: unknown server"
  end

  test "anything else is the usage", %{context: context} do
    assert MCP.call("bogus", context) == {:error, "usage: /mcp [reconnect <id>]"}
  end
end
