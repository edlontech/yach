defmodule Yach.Integration.MCPHTTPTest do
  @moduledoc """
  Context7 over streamable HTTP: probe, search, then one call.

  Also answers design open question 2 (does a reconnect reuse the MCP
  session?) informationally: it prints the server info seen before and after
  a stop and restart; nothing is asserted about it.
  """
  use Yach.DataCase, async: false
  use Yach.MCPCase

  @moduletag :integration
  @moduletag :tmp_dir
  @moduletag skip: System.get_env("CONTEXT7_API_KEY") in [nil, ""]

  alias Yach.MCP.Catalog
  alias Yach.MCP.Server

  test "search and call a hosted server", %{tmp_dir: tmp} do
    home = Path.join(tmp, "home")
    start_catalog!(home)

    write_mcp_exs(home, """
    context7: [
      transport: {:http, url: "https://mcp.context7.com/mcp",
                  headers: %{"CONTEXT7_API_KEY" => {:env, "CONTEXT7_API_KEY"}}}
    ]
    """)

    :ok = Catalog.reload(tmp)
    await(fn -> match?([%{tool_count: n}] when n > 0, Catalog.servers(["global"])) end, 30_000)
    assert [_ | _] = Catalog.search(["global"], "docs")

    context = %{deadline_ms: System.monotonic_time(:millisecond) + 60_000}
    args = %{"libraryName" => "elixir", "query" => "pattern matching"}

    assert {:ok, text} =
             Yach.MCP.call_tool("global", "context7", "resolve-library-id", args, context)

    assert text != ""

    server = Server.name("global", "context7")
    {:ok, first} = Server.ensure_ready(server, 30_000)
    before = Anubis.Client.get_server_info(first)
    :ok = Server.stop(server, :reconnect)
    {:ok, second} = Server.ensure_ready(server, 30_000)

    IO.puts(
      "context7 server info before: #{inspect(before)} after: #{inspect(Anubis.Client.get_server_info(second))}"
    )
  end
end
