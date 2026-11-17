defmodule Yach.Commands.MCPTest do
  use Yach.DataCase, async: false
  use Yach.MCPCase
  use Mimic

  @moduletag :tmp_dir

  alias Yach.Commands.MCP
  alias Yach.MCP.Catalog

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

    def handle_call({:ui, :open_url, url}, _from, owner) do
      send(owner, {:open_url, url})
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
    :ok = Catalog.reload(context.cwd)

    await(fn ->
      match?([%{tool_count: 8, status: :stopped}], Catalog.servers(["global"]))
    end)

    assert run("", context) ==
             "fake (global): stopped, 8 tools\n  warning: fake: direct tool missing is not in the catalog"
  end

  test "reconnect restarts a known server and reports an unknown one", %{
    home: home,
    context: context
  } do
    write_mcp_exs(home, fake(", lifecycle: :keep_alive"))
    :ok = Catalog.reload(context.cwd)
    await(fn -> match?([%{status: :ready}], Catalog.servers(["global"])) end)
    forward_telemetry([[:yach, :mcp, :server, :stop]])

    assert run("reconnect fake", context) == "reconnect fake: ok"
    assert_receive {:telemetry, _, %{reason: :reconnect}}, 1_000
    assert run("reconnect nope", context) == "reconnect nope: unknown server"
  end

  test "refresh re-reads a known server's tools and reports an unknown one", %{
    home: home,
    context: context
  } do
    write_mcp_exs(home, fake(", lifecycle: :keep_alive"))
    :ok = Catalog.reload(context.cwd)
    await(fn -> match?([%{status: :ready}], Catalog.servers(["global"])) end)
    forward_telemetry([[:yach, :mcp, :server, :stop]])

    assert run("refresh fake", context) == "refresh fake: ok"
    assert_receive {:telemetry, _, %{reason: :refresh}}, 1_000
    assert run("refresh nope", context) == "refresh nope: unknown server"
  end

  test "reload picks up config written after the catalog started", %{home: home, context: context} do
    assert run("", context) == "no MCP servers declared"

    write_mcp_exs(home, fake(", lifecycle: :keep_alive"))
    assert run("reload", context) == "reload: ok"
    await(fn -> match?([%{status: :ready}], Catalog.servers(["global"])) end)
  end

  test "reload reports skipped entries and config errors", %{home: home, context: context} do
    json = Path.join(home, ".config/mcp/mcp.json")
    File.mkdir_p!(Path.dirname(json))

    File.write!(
      json,
      JSON.encode!(%{"mcpServers" => %{"old" => %{"type" => "sse", "url" => "http://x"}}})
    )

    assert run("reload", context) ==
             "reload: ok\n  warning: old: unsupported transport type sse"

    File.write!(json, "{nope")

    assert run("reload", context) =~
             ~r/^reload: ok\n  warning: config error: .*mcp\.json: invalid JSON/
  end

  test "anything else is the usage", %{context: context} do
    assert MCP.call("bogus", context) ==
             {:error,
              "usage: /mcp [reload | reconnect <id> | refresh <id> | login <id> [<redirect-url>] | logout <id>]"}
  end

  describe "OAuth" do
    @target %{
      id: "linear",
      resource: "https://linear.example/mcp",
      client_id: nil,
      client_secret: nil
    }

    setup %{context: context} do
      cwd = context.cwd
      stub(Yach.MCP.Catalog, :auth_target, fn ^cwd, "linear" -> {:ok, @target} end)
      :ok
    end

    test "login opens the authorization URL, explains the paste fallback and reports the outcome",
         %{context: context} do
      test = self()

      expect(Yach.MCP.OAuth, :start_login, fn @target, notify ->
        send(test, {:notify_fun, notify})
        {:ok, "https://auth.example/authorize?x=1"}
      end)

      text = run("login linear", context)
      assert_received {:open_url, "https://auth.example/authorize?x=1"}
      assert text =~ "https://auth.example/authorize?x=1"
      assert text =~ "/mcp login linear <url>"

      assert_received {:notify_fun, notify}
      notify.({:signed_in, "linear"})
      assert_receive {:notify, "signed in to linear"}
      notify.({:login_failed, :timeout})
      assert_receive {:notify, "sign-in to linear timed out"}
    end

    test "login with a URL completes the pending sign-in", %{context: context} do
      url = "http://127.0.0.1:5/auth/callback?code=x&state=y"

      expect(Yach.MCP.OAuth, :complete_login, 3, fn "https://linear.example/mcp", ^url ->
        Process.get(:complete, :ok)
      end)

      MCP.call("login linear #{url}", context)
      refute_receive {:notify, _}, 50
      Process.put(:complete, {:error, :invalid_url})

      assert run("login linear #{url}", context) ==
               "that URL does not match the pending sign-in for linear"

      Process.put(:complete, {:error, :no_pending_login})

      assert run("login linear #{url}", context) ==
               "no sign-in in progress for linear; run /mcp login linear"
    end

    test "logout signs out and errors are reported", %{context: context} do
      expect(Yach.MCP.OAuth, :logout, fn "https://linear.example/mcp" -> :ok end)
      assert run("logout linear", context) == "signed out of linear"

      stub(Yach.MCP.Catalog, :auth_target, fn _cwd, "local" ->
        {:error, "local does not use OAuth"}
      end)

      assert run("login local", context) == "login local: local does not use OAuth"
    end
  end
end
