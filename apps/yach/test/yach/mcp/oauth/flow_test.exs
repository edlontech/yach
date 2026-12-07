defmodule Yach.MCP.OAuth.FlowTest do
  use ExUnit.Case, async: true
  use Mimic

  alias Anubis.Client.Authorization
  alias Anubis.Client.Authorization.Metadata
  alias Anubis.MCP.Error
  alias Yach.MCP.OAuth.Flow

  @mcp "https://mcp.example.com/mcp"

  defp metadata(overrides \\ %{}) do
    struct!(
      Metadata,
      Map.merge(
        %{
          mcp_url: @mcp,
          resource: @mcp,
          resource_metadata_uri:
            "https://mcp.example.com/.well-known/oauth-protected-resource/mcp",
          authorization_server: "https://auth.example.com",
          authorization_endpoint: "https://auth.example.com/authorize",
          token_endpoint: "https://auth.example.com/token",
          registration_endpoint: "https://auth.example.com/register",
          code_challenge_methods_supported: ["S256"],
          response_types_supported: ["code"]
        },
        overrides
      )
    )
  end

  defp respond(status, body) do
    test = self()

    stub(Quiver, :request, fn request, [name: Yach.MCP.Quiver] ++ _opts ->
      send(test, {:http, request})

      {:ok,
       %Quiver.Response{
         status: status,
         headers: [{"content-type", "application/json"}],
         body: JSON.encode!(body)
       }}
    end)
  end

  describe "register/2" do
    test "registers a public client and honours a returned secret" do
      respond(201, %{"client_id" => "c-1"})

      assert {:ok, %{client_id: "c-1", client_secret: nil, auth_method: nil}} =
               Flow.register(metadata(), "http://127.0.0.1:5000/auth/callback")

      assert_received {:http,
                       %Quiver.Request{
                         method: :post,
                         url: %URI{host: "auth.example.com", path: "/register"},
                         body: body
                       }}

      assert JSON.decode!(body) == %{
               "client_name" => "Yach",
               "redirect_uris" => ["http://127.0.0.1:5000/auth/callback"],
               "grant_types" => ["authorization_code", "refresh_token"],
               "response_types" => ["code"],
               "token_endpoint_auth_method" => "none"
             }

      respond(201, %{
        "client_id" => "c-2",
        "client_secret" => "s",
        "token_endpoint_auth_method" => "client_secret_basic"
      })

      assert {:ok, %{client_id: "c-2", client_secret: "s", auth_method: :client_secret_basic}} =
               Flow.register(metadata(), "http://127.0.0.1:5000/auth/callback")
    end

    test "a server without a registration endpoint needs a pre-registered client" do
      reject(&Quiver.request/2)

      assert {:error, "server needs a pre-registered client; set oauth: [client_id: ...]"} =
               Flow.register(
                 metadata(%{registration_endpoint: nil}),
                 "http://127.0.0.1:1/auth/callback"
               )
    end
  end

  @client %{client_id: "c-1", client_secret: nil, auth_method: nil}
  @redirect "http://127.0.0.1:5000/auth/callback"

  describe "authorize_url/4 and exchange/4" do
    test "the authorization URL carries PKCE S256, the resource and only a given scope" do
      {:ok, url, session} = Flow.authorize_url(metadata(), @client, @redirect, "read write")
      query = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      assert String.starts_with?(url, "https://auth.example.com/authorize?")

      assert %{
               "client_id" => "c-1",
               "code_challenge_method" => "S256",
               "resource" => @mcp,
               "scope" => "read write",
               "redirect_uri" => @redirect
             } = query

      assert query["state"] == session.state
      assert %{redirect_uri: @redirect, scope: "read write", code_verifier: verifier} = session

      assert query["code_challenge"] ==
               Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)

      {:ok, url, _session} = Flow.authorize_url(metadata(), @client, @redirect, nil)

      refute url
             |> URI.parse()
             |> Map.fetch!(:query)
             |> URI.decode_query()
             |> Map.has_key?("scope")
    end

    test "without a resource indicator no request carries one" do
      metadata = metadata(%{resource: nil})
      {:ok, url, session} = Flow.authorize_url(metadata, @client, @redirect, nil)

      refute url
             |> URI.parse()
             |> Map.fetch!(:query)
             |> URI.decode_query()
             |> Map.has_key?("resource")

      respond(200, %{"access_token" => "at", "token_type" => "Bearer"})

      assert {:ok, %{resource: @mcp, resource_indicator: nil}} =
               Flow.exchange(metadata, @client, session, %{
                 "state" => session.state,
                 "code" => "c"
               })

      assert_received {:http, %Quiver.Request{body: body}}
      refute Map.has_key?(URI.decode_query(body), "resource")
    end

    test "a denied or forged callback never reaches the token endpoint" do
      {:ok, _url, session} = Flow.authorize_url(metadata(), @client, @redirect, nil)
      reject(&Quiver.request/2)

      assert {:error, :cancelled} =
               Flow.exchange(metadata(), @client, session, %{"error" => "access_denied"})

      assert {:error, _} =
               Flow.exchange(metadata(), @client, session, %{"state" => "forged", "code" => "c"})
    end

    test "a code exchange sends the verifier and resource and keeps optional fields optional" do
      {:ok, _url, session} = Flow.authorize_url(metadata(), @client, @redirect, "read")
      respond(200, %{"access_token" => "at", "token_type" => "Bearer"})

      assert {:ok, record} =
               Flow.exchange(metadata(), @client, session, %{
                 "state" => session.state,
                 "code" => "c"
               })

      assert record == %{
               resource: @mcp,
               issuer: "https://auth.example.com",
               token_endpoint: "https://auth.example.com/token",
               client_id: "c-1",
               client_secret: nil,
               auth_method: nil,
               access_token: "at",
               refresh_token: nil,
               expires_at: nil,
               scope: "read",
               resource_indicator: @mcp
             }

      assert_received {:http, %Quiver.Request{url: %URI{path: "/token"}, body: body}}

      assert %{
               "grant_type" => "authorization_code",
               "code" => "c",
               "code_verifier" => verifier,
               "resource" => @mcp,
               "client_id" => "c-1"
             } = URI.decode_query(body)

      assert verifier == session.code_verifier
    end
  end

  describe "refresh/1" do
    @stored %{
      resource: @mcp,
      resource_indicator: @mcp,
      issuer: "https://auth.example.com",
      token_endpoint: "https://auth.example.com/token",
      client_id: "c-1",
      client_secret: nil,
      auth_method: nil,
      access_token: "old",
      refresh_token: "rt-1",
      expires_at: ~U[2026-01-01 00:00:00Z],
      scope: "read"
    }

    test "a refresh keeps the old refresh token when none is returned" do
      respond(200, %{"access_token" => "new", "token_type" => "Bearer", "expires_in" => 3600})

      assert {:ok, %{access_token: "new", refresh_token: "rt-1", scope: "read", expires_at: at}} =
               Flow.refresh(@stored)

      assert DateTime.diff(at, DateTime.utc_now()) in 3590..3600
      assert_received {:http, %Quiver.Request{body: body}}

      assert %{"grant_type" => "refresh_token", "refresh_token" => "rt-1", "resource" => @mcp} =
               URI.decode_query(body)
    end

    test "a token endpoint's own error text is shown only as a known code" do
      respond(400, %{"error" => "leaked-secret-value"})
      assert {:error, message} = Flow.refresh(@stored)
      refute message =~ "leaked"
      assert message == "token endpoint returned HTTP 400"
    end

    test "a refresh sends the stored indicator, none when it is nil" do
      for {record, expected} <- [
            {Map.put(@stored, :resource_indicator, "https://other/indicator"),
             "https://other/indicator"},
            {Map.put(@stored, :resource_indicator, nil), nil}
          ] do
        respond(200, %{"access_token" => "new", "token_type" => "Bearer"})
        assert {:ok, %{access_token: "new"}} = Flow.refresh(record)
        assert_received {:http, %Quiver.Request{body: body}}
        assert URI.decode_query(body)["resource"] == expected
      end
    end

    test "invalid_grant is a rejection, a server error is transient and leaks nothing" do
      respond(400, %{"error" => "invalid_grant"})
      assert Flow.refresh(@stored) == {:error, :rejected}

      respond(500, %{"detail" => "rt-1 exploded"})
      assert {:error, message} = Flow.refresh(@stored)
      assert message =~ "500"
      refute message =~ "rt-1"
    end
  end

  describe "discover/2" do
    test "returns metadata that supports S256 and refuses metadata that does not" do
      stub(Authorization, :discover, fn @mcp, _opts -> {:ok, metadata()} end)
      assert {:ok, %Metadata{resource: @mcp}} = Flow.discover(@mcp, nil)

      stub(Authorization, :discover, fn @mcp, _opts ->
        {:ok, metadata(%{code_challenge_methods_supported: ["plain"]})}
      end)

      assert {:error, "authorization server does not support PKCE S256"} =
               Flow.discover(@mcp, nil)
    end

    test "picks the first advertised issuer when the server lists several" do
      stub(Authorization, :discover, fn @mcp, opts ->
        case opts[:authorization_server] do
          nil ->
            {:error,
             Error.transport(:authorization_server_selection_required, %{
               authorization_servers: ["https://a.example.com", "https://b.example.com"]
             })}

          "https://a.example.com" ->
            {:ok, metadata(%{authorization_server: "https://a.example.com"})}
        end
      end)

      assert {:ok, %Metadata{authorization_server: "https://a.example.com"}} =
               Flow.discover(@mcp, nil)
    end

    test "a server without OAuth metadata gets an actionable message" do
      stub(Authorization, :discover, fn _url, _opts ->
        {:error, Error.transport(:metadata_not_found)}
      end)

      assert {:error,
              "server does not advertise OAuth; configure an authorization header instead"} =
               Flow.discover(@mcp, nil)
    end
  end
end
