defmodule Yach.Auth.ClaudeTest do
  use Yach.DataCase, async: false

  alias Assent.HTTPAdapter.HTTPResponse
  alias Sycophant.Error.Invalid.OAuthFailed
  alias Sycophant.OAuth.Credential
  alias Yach.Auth.Claude
  alias Yach.Auth.Claude.OAuth
  alias Yach.Auth.Store
  alias Yach.Error.Provider.Claude, as: ClaudeError
  alias Yach.MCP.OAuth.HTTP

  setup {Mimic, :verify_on_exit!}

  setup do
    Mimic.set_mimic_global()
    previous = Application.fetch_env!(:yach, :auth_dir)
    dir = Path.join(System.tmp_dir!(), "yach_claude_#{System.unique_integer([:positive])}")
    Application.put_env(:yach, :auth_dir, dir)

    on_exit(fn ->
      Claude.cancel_login()
      Application.put_env(:yach, :auth_dir, previous)
      File.rm_rf!(dir)
    end)

    :ok
  end

  defp credential(access, expires_in) do
    %Credential{
      access_token: access,
      refresh_token: "refresh-" <> access,
      id_token: "",
      token_type: "Bearer",
      client_id: "9d1c250a-e61b-44d9-88ed-5944d1962f5e",
      issuer: "https://claude.ai",
      subject: "account-uuid",
      email: "owner@example.com",
      scopes: ["user:inference"],
      expires_at: DateTime.add(DateTime.utc_now(:second), expires_in),
      obtained_at: DateTime.utc_now(:second)
    }
  end

  defp sign_in(credential) do
    record = %{
      host_id: "urn:uuid:6ef37cc8-06fc-45fd-b311-df3a016e4fad",
      client_id: credential.client_id,
      email: credential.email,
      id_token: nil,
      credential: credential
    }

    :ok = Store.write("anthropic_claude", record)
  end

  defp token_response(body, status \\ 200),
    do: {:ok, %HTTPResponse{status: status, headers: [], body: JSON.encode!(body)}}

  describe "OAuth client" do
    test "the authorization URL uses PKCE with a state separate from the verifier" do
      {url, session} = OAuth.authorize_url("http://localhost:53692/callback")
      %URI{host: "claude.ai", path: "/oauth/authorize", query: query} = URI.parse(url)
      params = URI.decode_query(query)

      assert params["client_id"] == "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
      assert params["redirect_uri"] == "http://localhost:53692/callback"
      assert params["scope"] =~ "user:inference"
      assert params["code"] == "true"
      assert params["state"] == session.state
      assert session.state != session.verifier

      assert params["code_challenge"] ==
               Base.url_encode64(:crypto.hash(:sha256, session.verifier), padding: false)
    end

    test "exchange posts the code and verifier and keeps the account email" do
      {_url, session} = OAuth.authorize_url("http://localhost:1/callback")

      Mimic.expect(HTTP, :request, fn :post,
                                      "https://platform.claude.com/v1/oauth/token",
                                      body,
                                      _h ->
        assert %{
                 "grant_type" => "authorization_code",
                 "code" => "c",
                 "code_verifier" => verifier,
                 "redirect_uri" => "http://localhost:1/callback"
               } = JSON.decode!(body)

        assert verifier == session.verifier

        token_response(%{
          "access_token" => "sk-ant-oat01-a",
          "refresh_token" => "sk-ant-ort01-r",
          "expires_in" => 28_800,
          "scope" => "user:inference user:profile",
          "account" => %{"uuid" => "acc", "email_address" => "me@example.com"}
        })
      end)

      assert {:ok, %Credential{} = credential} =
               OAuth.exchange(session, %{"code" => "c", "state" => session.state})

      assert credential.access_token == "sk-ant-oat01-a"
      assert credential.email == "me@example.com"
      assert credential.scopes == ["user:inference", "user:profile"]
    end

    test "exchange refuses a wrong state or a denied callback without a request" do
      {_url, session} = OAuth.authorize_url("http://localhost:1/callback")
      Mimic.reject(HTTP, :request, 4)

      assert {:error, %OAuthFailed{}} =
               OAuth.exchange(session, %{"code" => "c", "state" => "other"})

      assert {:error, %OAuthFailed{code: "access_denied"}} =
               OAuth.exchange(session, %{"error" => "access_denied"})
    end

    test "refresh keeps the old refresh token when the response omits one" do
      Mimic.expect(HTTP, :request, fn :post, _url, body, _headers ->
        assert %{"grant_type" => "refresh_token", "refresh_token" => "refresh-old"} =
                 JSON.decode!(body)

        token_response(%{"access_token" => "new", "expires_in" => 3600})
      end)

      assert {:ok,
              %{access_token: "new", refresh_token: "refresh-old", email: "owner@example.com"}} =
               OAuth.refresh(credential("old", 0))
    end
  end

  test "returns a valid token without taking the lease" do
    sign_in(credential("valid", 3600))
    Mimic.reject(Yach.Auth.Lease, :with_lease, 3)

    assert Claude.access_token() == {:ok, "valid"}
    assert {:signed_in, %{email: "owner@example.com"}} = Claude.status()
  end

  test "an expiring token is refreshed and saved" do
    sign_in(credential("stale", 60))

    Mimic.expect(OAuth, :refresh, fn %Credential{access_token: "stale"} ->
      {:ok, credential("rotated", 3600)}
    end)

    assert Claude.access_token() == {:ok, "rotated"}

    assert {:ok, %{credential: %Credential{access_token: "rotated"}}} =
             Store.read("anthropic_claude")
  end

  test "a refused refresh signs out and asks for a new login" do
    sign_in(credential("stale", 60))

    Mimic.expect(OAuth, :refresh, fn _credential ->
      {:error, OAuthFailed.exception(reason: "bad", code: "invalid_grant")}
    end)

    assert Claude.access_token() == {:error, %ClaudeError{reason: :relogin}}
    assert Claude.status() == :signed_out
    assert Claude.access_token() == {:error, %ClaudeError{reason: :signed_out}}
  end

  test "logout drops the credential" do
    sign_in(credential("valid", 3600))
    assert Claude.logout() == :ok
    assert Claude.status() == :signed_out
  end

  test "login completes through the loopback listener and reports the plan" do
    Mimic.expect(OAuth, :exchange, fn _session, %{"code" => "c"} ->
      {:ok, credential("new", 3600)}
    end)

    Mimic.expect(OAuth, :profile, fn "new" ->
      {:ok, %{email: "owner@example.com", organization_type: "claude_max"}}
    end)

    assert {:ok, url} = Claude.start_login(self())
    params = URI.decode_query(URI.parse(url).query)
    assert params["redirect_uri"] =~ ~r{^http://localhost:\d+/callback$}

    %URI{port: port, path: path} = URI.parse(params["redirect_uri"])
    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    query = URI.encode_query(%{"code" => "c", "state" => params["state"]})
    :ok = :gen_tcp.send(client, "GET #{path}?#{query} HTTP/1.1\r\nHost: localhost\r\n\r\n")
    assert {:ok, "HTTP/1.1 200 OK" <> _} = :gen_tcp.recv(client, 0, 1_000)

    assert_receive {Claude,
                    {:signed_in,
                     %{email: "owner@example.com", profile: %{organization_type: "claude_max"}}}}

    assert Claude.access_token() == {:ok, "new"}
  end

  test "a pasted redirect URL completes the login only with the pending state" do
    Mimic.expect(OAuth, :exchange, fn _session, _params -> {:ok, credential("pasted", 3600)} end)
    Mimic.expect(OAuth, :profile, fn _token -> {:error, "HTTP 500"} end)

    assert Claude.complete_login("http://localhost:1/callback?code=c&state=s") ==
             {:error, :no_pending_login}

    assert {:ok, url} = Claude.start_login(self())
    %{"redirect_uri" => redirect, "state" => state} = URI.decode_query(URI.parse(url).query)

    assert Claude.complete_login(redirect <> "?code=c&state=wrong") == {:error, :invalid_url}
    assert Claude.complete_login(redirect <> "?code=c&state=#{state}") == :ok
    assert_receive {Claude, {:signed_in, %{email: "owner@example.com", profile: nil}}}
  end
end
