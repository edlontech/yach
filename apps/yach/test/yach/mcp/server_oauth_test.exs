defmodule Yach.MCP.ServerOAuthTest do
  use Yach.DataCase, async: false
  use Yach.MCPCase
  use Mimic

  alias Anubis.Client.Authorization.Challenge
  alias Anubis.MCP.Error, as: MCPError
  alias Yach.Error.Tool.Failed
  alias Yach.MCP.OAuth
  alias Yach.MCP.Server

  @url "https://mcp.example.com/mcp"

  setup :set_mimic_global

  setup do
    test = self()
    {:ok, script} = Agent.start_link(fn -> %{} end)

    stub(Anubis.Client.Supervisor, :start_link, fn opts ->
      send(test, {:client_started, opts[:transport]})
      Agent.start_link(fn -> nil end, name: opts[:name])
    end)

    stub(Anubis.Client, :await_ready, fn _client, _opts -> next(script, :await_ready, :ok) end)
    stub(Anubis.Client, :list_tools, fn _client, _opts -> {:ok, %{result: %{"tools" => []}}} end)
    stub(Anubis.Client, :get_server_info, fn _client, _opts -> %{} end)
    stub(Anubis.Client, :register_elicitation_callback, fn _client, _fun -> :ok end)

    stub(OAuth, :access_token, fn _resource, opts ->
      send(test, {:access_token, opts[:reject]})
      next(script, :access_token, :signed_out)
    end)

    stub(OAuth, :challenged, fn resource, challenge ->
      send(test, {:challenged, resource, challenge})
      :ok
    end)

    %{script: script}
  end

  defp next(script, key, default) do
    Agent.get_and_update(script, fn map ->
      case Map.get(map, key, []) do
        [value | rest] -> {value, Map.put(map, key, rest)}
        [] -> {default, map}
      end
    end)
  end

  defp script(script, key, values), do: Agent.update(script, &Map.put(&1, key, values))

  defp declaration(headers \\ %{}) do
    fake_declaration(
      id: "remote",
      transport:
        {:http, %{url: @url, headers: headers, oauth: %{client_id: nil, client_secret: nil}}}
    )
  end

  defp challenge(status, error \\ nil),
    do: %Challenge{mcp_url: @url, status: status, error: error}

  defp auth_error(challenge),
    do:
      {:error,
       MCPError.transport(:send_failure, %{
         original_reason: {:authorization_required, challenge}
       })}

  defp headers({:streamable_http, opts}), do: opts[:headers]

  describe "starting an http server" do
    test "without a token a challenge means needs sign-in", %{script: script} do
      script(script, :await_ready, [auth_error(challenge(401))])
      server = start_owner!(declaration())

      assert {:error, %Failed{reason: "sign-in required, run /mcp login remote"}} =
               Server.ensure_ready(server, 5_000)

      assert_received {:challenged, @url, %Challenge{status: 401}}
      assert %{status: :needs_auth} = Server.status(server)
    end

    test "a stored token is sent as a bearer header and never kept", %{script: script} do
      script(script, :access_token, [{:ok, "tok-1", "fp-1"}])
      server = start_owner!(declaration())

      assert {:ok, _client} = Server.ensure_ready(server, 5_000)
      assert_received {:client_started, transport}
      assert headers(transport)["authorization"] == "Bearer tok-1"
      refute inspect(:sys.get_state(GenServer.whereis(server))) =~ "tok-1"
    end

    test "a rejected token is refreshed once, then needs sign-in", %{script: script} do
      script(script, :access_token, [{:ok, "tok-1", "fp-1"}, {:ok, "tok-2", "fp-2"}])
      script(script, :await_ready, [auth_error(challenge(401)), :ok])
      server = start_owner!(declaration())

      assert {:ok, _client} = Server.ensure_ready(server, 5_000)
      assert_received {:access_token, nil}
      assert_received {:access_token, "fp-1"}

      :ok = Server.stop(server, :test)
      script(script, :access_token, [{:ok, "tok-3", "fp-3"}, {:ok, "tok-4", "fp-4"}])
      script(script, :await_ready, [auth_error(challenge(401)), auth_error(challenge(401))])

      assert {:error, %Failed{reason: "sign-in required, run /mcp login remote"}} =
               Server.ensure_ready(server, 5_000)

      assert %{status: :needs_auth} = Server.status(server)
    end

    test "a static authorization header skips OAuth", %{script: script} do
      reject(&OAuth.access_token/2)
      script(script, :await_ready, [auth_error(challenge(401))])
      server = start_owner!(declaration(%{"Authorization" => "Bearer static"}))

      assert {:error, %Failed{reason: "server rejected the configured authorization header"}} =
               Server.ensure_ready(server, 5_000)

      assert %{status: :failed} = Server.status(server)
    end
  end

  describe "Yach.MCP.call_tool/5" do
    setup %{script: script} do
      scope = unique_scope_key()
      decl = declaration()
      server = start_owner!(decl, scope)
      stub(Yach.MCP.Catalog, :declaration, fn ^scope, "remote", "echo" -> {:ok, decl} end)
      script(script, :access_token, [{:ok, "tok-1", "fp-1"}, {:ok, "tok-2", "fp-2"}])
      test = self()

      call = fn ->
        Yach.MCP.call_tool(scope, "remote", "echo", %{}, %{deadline_ms: nil})
      end

      stub(Anubis.Client, :call_tool, fn _client, "echo", _args, _opts ->
        send(test, :tool_called)

        next(
          script,
          :call_tool,
          {:ok,
           %{is_error: false, result: %{"content" => [%{"type" => "text", "text" => "done"}]}}}
        )
      end)

      %{call: call, server: server}
    end

    test "a mid-call 401 refreshes, restarts and retries once", %{script: script, call: call} do
      script(script, :call_tool, [auth_error(challenge(401))])

      assert call.() == {:ok, "done"}
      assert_received {:access_token, "fp-1"}
      assert_received :tool_called
      assert_received :tool_called
    end

    test "two 401s in a row return the sign-in error", %{script: script, call: call} do
      script(script, :call_tool, [auth_error(challenge(401)), auth_error(challenge(401))])

      assert {:error, %Failed{reason: "sign-in required, run /mcp login remote"}} = call.()
      assert_received :tool_called
      assert_received :tool_called
      refute_received :tool_called
    end

    test "insufficient scope needs sign-in without a retry", %{
      script: script,
      call: call,
      server: server
    } do
      script(script, :call_tool, [auth_error(challenge(403, "insufficient_scope"))])

      assert {:error, %Failed{reason: "sign-in required, run /mcp login remote"}} = call.()
      assert_received :tool_called
      refute_received :tool_called
      assert_received {:challenged, @url, %Challenge{status: 403}}
      assert %{status: :needs_auth} = Server.status(server)
    end
  end

  test "a crash report never shows the bearer token being handed over" do
    message =
      {:prepared, make_ref(),
       {:ok, {:streamable_http, headers: %{"authorization" => "Bearer tok-secret"}}, %{}}}

    refute inspect(Server.format_status(%{state: %{}, message: message})) =~ "tok-secret"
  end

  describe "auth_failed/3" do
    test "a stale client gets :retry and a stale prepare result is ignored", %{script: script} do
      script(script, :access_token, [{:ok, "tok-1", "fp-1"}])
      server = start_owner!(declaration())
      {:ok, client} = Server.ensure_ready(server, 5_000)

      assert Server.auth_failed(server, self(), challenge(401)) == :retry
      send(GenServer.whereis(server), {:prepared, make_ref(), {:error, "stale"}})
      assert %{status: :ready} = Server.status(server)
      assert {:ok, ^client} = Server.ensure_ready(server, 5_000)
    end
  end
end
