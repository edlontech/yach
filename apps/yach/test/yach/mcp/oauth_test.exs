defmodule Yach.MCP.OAuthTest do
  use Yach.DataCase, async: false
  use Mimic

  alias Yach.MCP.OAuth
  alias Yach.MCP.OAuth.Flow
  alias Yach.MCP.OAuth.Store

  setup :set_mimic_global

  setup do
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

    %{resource: "https://mcp#{System.unique_integer([:positive])}.example.com/mcp"}
  end

  defp record(resource, overrides) do
    Map.merge(
      %{
        resource: resource,
        issuer: "https://auth.example.com",
        token_endpoint: "https://auth.example.com/token",
        client_id: "c",
        client_secret: nil,
        auth_method: nil,
        access_token: "old",
        refresh_token: "rt",
        expires_at: nil,
        scope: nil
      },
      overrides
    )
  end

  defp in_seconds(s), do: DateTime.add(DateTime.utc_now(), s)
  defp fp(token), do: binary_part(:crypto.hash(:sha256, token), 0, 16)

  defp http(url, headers \\ %{}),
    do: %{
      transport:
        {:http, %{url: url, headers: headers, oauth: %{client_id: nil, client_secret: nil}}}
    }

  test "resource_of/1 canonicalizes http URLs and skips stdio and static authorization" do
    assert OAuth.resource_of(http("HTTPS://Example.com:443/mcp?x=1#frag")) ==
             {:ok, "https://example.com/mcp?x=1"}

    assert OAuth.resource_of(http("http://127.0.0.1:8080/mcp")) ==
             {:ok, "http://127.0.0.1:8080/mcp"}

    assert OAuth.resource_of(%{transport: {:stdio, %{command: "x"}}}) == :none
    assert OAuth.resource_of(http("https://x/mcp", %{"Authorization" => "Bearer t"})) == :none

    assert {:error, _} = OAuth.resource_of(http({:env, "YACH_OAUTH_TEST_UNSET_URL"}))
  end

  test "challenges are remembered per resource and hidden from process inspection", %{resource: r} do
    challenge = %Anubis.Client.Authorization.Challenge{
      mcp_url: r,
      status: 403,
      scope: "secret-scope"
    }

    assert OAuth.challenge(r) == nil
    :ok = OAuth.challenged(r, challenge)
    assert OAuth.challenge(r) == challenge
    refute inspect(:sys.get_status(OAuth)) =~ "secret-scope"
  end

  test "a crash report never shows the message being handled" do
    status = %{
      state: %{known: %{}, challenges: %{}, logins: %{}},
      message: {:login, :socket, %{session: %{code_verifier: "secret-verifier"}}}
    }

    refute inspect(OAuth.format_status(status)) =~ "secret-verifier"
  end

  test "signed_in?/1 reads the keychain once per resource", %{resource: r} do
    :ok = Store.put(record(r, %{}))
    expect(HushOsKeychain, :fetch, 1, fn _service -> {:ok, "ignored"} end)
    refute OAuth.signed_in?(r)
    refute OAuth.signed_in?(r)
  end

  describe "access_token/2" do
    test "a fresh token is returned without refreshing", %{resource: r} do
      :ok = Store.put(record(r, %{expires_at: in_seconds(3600)}))
      reject(&Flow.refresh/1)
      assert OAuth.access_token(r) == {:ok, "old", fp("old")}
    end

    test "an expiring or rejected token is refreshed once and stored", %{resource: r} do
      :ok = Store.put(record(r, %{expires_at: in_seconds(30)}))

      expect(Flow, :refresh, fn %{access_token: "old"} = rec ->
        {:ok, %{rec | access_token: "new"}}
      end)

      assert OAuth.access_token(r) == {:ok, "new", fp("new")}
      assert {:ok, %{access_token: "new"}} = Store.fetch(r)

      expect(Flow, :refresh, fn rec -> {:ok, %{rec | access_token: "newer"}} end)
      assert OAuth.access_token(r, reject: fp("new")) == {:ok, "newer", fp("newer")}
    end

    test "a token refreshed elsewhere before the lease re-read is used as is", %{resource: r} do
      :ok = Store.put(record(r, %{expires_at: in_seconds(10)}))
      reject(&Flow.refresh/1)

      stub(Yach.Auth.Lease, :with_lease, fn _name, fun, _opts ->
        :ok = Store.put(record(r, %{access_token: "theirs", expires_at: in_seconds(3600)}))
        fun.()
      end)

      assert OAuth.access_token(r) == {:ok, "theirs", fp("theirs")}
    end

    test "a rejected refresh drops the record and signs out", %{resource: r} do
      :ok = Store.put(record(r, %{expires_at: in_seconds(-1)}))
      assert OAuth.signed_in?(r)
      expect(Flow, :refresh, fn _rec -> {:error, :rejected} end)

      assert OAuth.access_token(r) == :signed_out
      assert Store.fetch(r) == :not_found
      refute OAuth.signed_in?(r)
    end

    test "a transient failure or lease timeout keeps the record", %{resource: r} do
      :ok = Store.put(record(r, %{expires_at: in_seconds(-1)}))
      expect(Flow, :refresh, fn _rec -> {:error, "token endpoint returned HTTP 500"} end)
      assert OAuth.access_token(r) == {:error, "token endpoint returned HTTP 500"}
      assert {:ok, %{access_token: "old"}} = Store.fetch(r)

      stub(Yach.Auth.Lease, :with_lease, fn _name, _fun, _opts -> {:error, :lease_timeout} end)
      assert OAuth.access_token(r) == {:error, "timed out waiting for a token refresh"}
    end

    test "no record or no keychain means signed out", %{resource: r} do
      assert OAuth.access_token(r) == :signed_out

      stub(HushOsKeychain, :fetch, fn _service ->
        {:error, {:unavailable, "no secret service"}}
      end)

      assert OAuth.access_token(r) == :signed_out
    end
  end
end
