defmodule Yach.MCP.OAuthLoginTest do
  use Yach.DataCase, async: false
  use Mimic

  alias Anubis.Client.Authorization.Metadata
  alias Yach.MCP.OAuth
  alias Yach.MCP.OAuth.Flow
  alias Yach.MCP.OAuth.Store

  setup :set_mimic_global

  setup do
    test = self()
    {:ok, keychain} = Agent.start_link(fn -> %{} end)

    stub(HushOsKeychain, :fetch, fn service ->
      case Agent.get(keychain, &Map.get(&1, service)) do
        nil -> {:error, :not_found}
        secret -> {:ok, secret}
      end
    end)

    stub(HushOsKeychain, :put, fn service, secret ->
      Agent.update(keychain, &Map.put(&1, service, secret))
    end)

    stub(HushOsKeychain, :delete, fn service ->
      Agent.update(keychain, &Map.delete(&1, service))
    end)

    resource = "https://mcp#{System.unique_integer([:positive])}.example.com/mcp"

    stub(Flow, :discover, fn url, _challenge -> {:ok, metadata(url)} end)

    stub(Flow, :register, fn _metadata, redirect_uri ->
      send(test, {:registered, redirect_uri})
      {:ok, %{client_id: "dcr-client", client_secret: nil, auth_method: nil}}
    end)

    stub(Flow, :exchange, fn metadata, client, _session, params ->
      send(test, {:exchanged, params["code"]})
      {:ok, record(metadata.mcp_url, client.client_id)}
    end)

    stub(Yach.MCP.Catalog, :restart_resource, fn r ->
      send(test, {:restarted, r})
      :ok
    end)

    on_exit(fn -> OAuth.cancel_login(resource) end)

    %{
      resource: resource,
      target: %{id: "linear", resource: resource, client_id: nil, client_secret: nil},
      notify: fn outcome -> send(test, {:outcome, outcome}) end
    }
  end

  defp metadata(resource) do
    %Metadata{
      mcp_url: resource,
      resource: resource,
      resource_metadata_uri: resource <> "/meta",
      authorization_server: "https://auth.example.com",
      authorization_endpoint: "https://auth.example.com/authorize",
      token_endpoint: "https://auth.example.com/token",
      registration_endpoint: "https://auth.example.com/register",
      code_challenge_methods_supported: ["S256"]
    }
  end

  defp record(resource, client_id) do
    %{
      resource: resource,
      issuer: "https://auth.example.com",
      token_endpoint: "https://auth.example.com/token",
      client_id: client_id,
      client_secret: nil,
      auth_method: nil,
      access_token: "fresh",
      refresh_token: "rt",
      expires_at: nil,
      scope: nil
    }
  end

  defp query(url), do: URI.decode_query(URI.parse(url).query)

  defp callback_url(url, params),
    do: query(url)["redirect_uri"] <> "?" <> URI.encode_query(params)

  defp get(url) do
    %URI{port: port, path: path, query: query} = URI.parse(url)
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    :ok = :gen_tcp.send(socket, "GET #{path}?#{query} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
    response = receive_all(socket, "")
    :gen_tcp.close(socket)
    response
  end

  defp receive_all(socket, acc) do
    case :gen_tcp.recv(socket, 0, 1_000) do
      {:ok, data} -> receive_all(socket, acc <> data)
      {:error, _closed} -> acc
    end
  end

  test "a loopback callback with the right state signs in and restarts the resource", %{
    resource: r,
    target: target,
    notify: notify
  } do
    assert {:ok, url} = OAuth.start_login(target, notify)
    assert_received {:registered, "http://127.0.0.1:" <> _}
    state = query(url)["state"]

    forged = String.duplicate("x", byte_size(state))
    assert get(callback_url(url, %{"code" => "c", "state" => forged})) =~ "200"
    refute_receive {:exchanged, _}, 100

    assert get(callback_url(url, %{"code" => "c", "state" => state})) =~ "200"
    assert_receive {:outcome, {:signed_in, "linear"}}, 2_000
    assert_received {:exchanged, "c"}
    assert_received {:restarted, ^r}
    assert {:ok, %{access_token: "fresh", client_id: "dcr-client"}} = Store.fetch(r)
    assert OAuth.signed_in?(r)
  end

  test "a callback on another sign-in's listener leaves that listener accepting", %{
    target: target,
    notify: notify
  } do
    other = "https://other#{System.unique_integer([:positive])}.example.com/mcp"
    on_exit(fn -> OAuth.cancel_login(other) end)
    {:ok, url_a} = OAuth.start_login(target, notify)
    {:ok, url_b} = OAuth.start_login(%{target | id: "other", resource: other}, notify)

    get(callback_url(url_b, %{"code" => "a", "state" => query(url_a)["state"]}))
    assert_receive {:outcome, {:signed_in, "linear"}}, 2_000

    assert get(callback_url(url_b, %{"code" => "b", "state" => query(url_b)["state"]})) =~ "200"
    assert_receive {:outcome, {:signed_in, "other"}}, 2_000
  end

  test "a pasted redirect URL completes the sign-in only with the right path and state", %{
    resource: r,
    target: target,
    notify: notify
  } do
    assert OAuth.complete_login(r, "http://127.0.0.1:1/auth/callback?code=c") ==
             {:error, :no_pending_login}

    {:ok, url} = OAuth.start_login(target, notify)
    state = query(url)["state"]

    assert OAuth.complete_login(r, "http://127.0.0.1:1/elsewhere?code=c&state=#{state}") ==
             {:error, :invalid_url}

    forged = String.duplicate("x", byte_size(state))

    assert OAuth.complete_login(r, "http://127.0.0.1:1/auth/callback?code=c&state=#{forged}") ==
             {:error, :invalid_url}

    assert OAuth.complete_login(r, "http://127.0.0.1:1/auth/callback?code=c&state=#{state}") ==
             :ok

    assert_receive {:outcome, {:signed_in, "linear"}}, 2_000
  end

  test "a configured client skips registration and the challenge scope is requested", %{
    resource: r,
    target: target,
    notify: notify
  } do
    reject(&Flow.register/2)

    :ok =
      OAuth.challenged(r, %Anubis.Client.Authorization.Challenge{
        mcp_url: r,
        status: 403,
        scope: "admin"
      })

    {:ok, url} = OAuth.start_login(%{target | client_id: "pre", client_secret: "s"}, notify)

    assert %{"client_id" => "pre", "scope" => "admin"} = query(url)
  end

  test "a target with metadata skips discovery and authorizes against it", %{
    resource: r,
    target: target,
    notify: notify
  } do
    reject(&Flow.discover/2)

    other = %{metadata("https://agent.example.com/rpc") | resource: nil}

    assert {:error, "sign-in metadata is for another endpoint"} =
             OAuth.start_login(Map.put(target, :metadata, other), notify)

    metadata = %{
      metadata(r)
      | resource: nil,
        authorization_endpoint: "https://login.agent.example.com/authorize",
        scopes_supported: ["agent.read"]
    }

    {:ok, url} = OAuth.start_login(Map.put(target, :metadata, metadata), notify)

    assert String.starts_with?(url, "https://login.agent.example.com/authorize?")
    assert %{"scope" => "agent.read"} = query = query(url)
    refute Map.has_key?(query, "resource")
  end

  test "canonical/1 normalizes scheme, host and default port" do
    assert OAuth.canonical("HTTPS://Agent.Example.com:443/rpc#x") ==
             {:ok, "https://agent.example.com/rpc"}

    assert {:error, _} = OAuth.canonical("ftp://x")
  end

  test "a replaced, cancelled or expired sign-in is told so and stops listening", %{
    resource: r,
    target: target,
    notify: notify
  } do
    {:ok, first} = OAuth.start_login(target, notify)
    {:ok, _second} = OAuth.start_login(target, notify)
    assert_receive {:outcome, {:login_failed, :cancelled}}, 1_000

    assert {:error, :econnrefused} =
             :gen_tcp.connect({127, 0, 0, 1}, URI.parse(query(first)["redirect_uri"]).port, [])

    :ok = OAuth.cancel_login(r)
    assert_receive {:outcome, {:login_failed, :cancelled}}, 1_000

    Supervisor.terminate_child(Yach.Supervisor, OAuth)
    {:ok, pid} = GenServer.start(OAuth, [login_timeout: 50], name: OAuth)

    on_exit(fn ->
      if Process.alive?(pid), do: GenServer.stop(pid)
      Supervisor.restart_child(Yach.Supervisor, OAuth)
    end)

    {:ok, _url} = OAuth.start_login(target, notify)
    assert_receive {:outcome, {:login_failed, :timeout}}, 1_000
  end

  test "a denied consent or a failed save is reported", %{
    target: target,
    notify: notify
  } do
    stub(Flow, :exchange, fn _m, _c, _s, _p -> {:error, :cancelled} end)
    {:ok, url} = OAuth.start_login(target, notify)
    get(callback_url(url, %{"error" => "access_denied", "state" => query(url)["state"]}))
    assert_receive {:outcome, {:login_failed, :cancelled}}, 2_000

    stub(Flow, :exchange, fn m, c, _s, _p -> {:ok, record(m.mcp_url, c.client_id)} end)
    stub(HushOsKeychain, :put, fn _service, _secret -> {:error, {:access_denied, "locked"}} end)
    {:ok, url} = OAuth.start_login(target, notify)
    get(callback_url(url, %{"code" => "c", "state" => query(url)["state"]}))
    assert_receive {:outcome, {:login_failed, message}}, 2_000
    assert message =~ "locked"
  end

  test "logout deletes the record and restarts the resource", %{resource: r} do
    :ok = Store.put(record(r, "c"))
    assert OAuth.signed_in?(r)

    assert OAuth.logout(r) == :ok
    assert Store.fetch(r) == :not_found
    refute OAuth.signed_in?(r)
    assert_received {:restarted, ^r}
  end

  test "a raising notify cannot take the owner down, and pending sign-ins stay hidden", %{
    target: target
  } do
    pid = Process.whereis(OAuth)
    {:ok, url} = OAuth.start_login(target, fn _outcome -> raise "boom" end)
    refute inspect(:sys.get_status(OAuth)) =~ query(url)["state"]

    ExUnit.CaptureLog.capture_log(fn ->
      :ok = OAuth.cancel_login(target.resource)
      Process.sleep(50)
    end)

    assert Process.whereis(OAuth) == pid
  end
end
