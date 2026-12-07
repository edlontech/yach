defmodule Yach.MCP.OAuth.Flow do
  @moduledoc """
  The stateless protocol steps of MCP OAuth: discovery, dynamic client
  registration (RFC 7591), the authorization URL with PKCE S256 and the
  resource indicator (RFC 8707), the code exchange and refresh.

  The token record keeps the resource indicator it was issued for, so a
  refresh repeats it (for MCP the discovered resource, which may be the
  server's origin rather than its URL; none for A2A agents). Records stored
  before the indicator was kept refresh with their resource URL.

  Discovery is `Anubis.Client.Authorization.discover/2` over the `Anubis.Finch`
  pool; the token endpoint is driven through `Assent.Strategy.OAuth2`, and it
  and client registration go through `Yach.MCP.OAuth.HTTP`. Error messages
  never carry tokens, secrets or response bodies.
  """

  alias Anubis.Client.Authorization
  alias Anubis.Client.Authorization.Metadata
  alias Anubis.MCP.Error
  alias Assent.HTTPAdapter.HTTPResponse
  alias Assent.Strategy.OAuth2
  alias Yach.MCP.OAuth.HTTP

  @no_oauth "server does not advertise OAuth; configure an authorization header instead"
  @auth_methods %{
    "client_secret_post" => :client_secret_post,
    "client_secret_basic" => :client_secret_basic
  }

  @typedoc """
  Authorization metadata. `resource` is the resource indicator to send, nil
  for A2A agents, which take none.
  """
  @type metadata :: %Metadata{resource: String.t() | nil}

  @type client :: %{
          client_id: String.t(),
          client_secret: String.t() | nil,
          auth_method: nil | :client_secret_post | :client_secret_basic
        }
  @type session :: %{
          state: String.t(),
          code_verifier: String.t(),
          redirect_uri: String.t(),
          scope: String.t() | nil
        }

  @doc """
  Discovers the OAuth metadata of the MCP server at `url`, using `challenge`
  when it was issued for that URL. Selects the first advertised authorization
  server when there are several and refuses servers without PKCE S256.
  """
  @spec discover(String.t(), Authorization.Challenge.t() | nil) ::
          {:ok, Metadata.t()} | {:error, String.t()}
  def discover(url, challenge) do
    challenge = if challenge && challenge.mcp_url == url, do: challenge
    opts = [challenge: challenge, finch_name: Anubis.Finch, allow_insecure_localhost: true]

    case Authorization.discover(url, opts) do
      {:error,
       %Error{
         reason: :authorization_server_selection_required,
         data: %{authorization_servers: [first | _]}
       }} ->
        url |> Authorization.discover([{:authorization_server, first} | opts]) |> checked()

      result ->
        checked(result)
    end
  end

  @doc """
  Registers Yach as a public client with `redirect_uri` through the server's
  registration endpoint, honouring a client secret the server insists on.
  """
  @spec register(metadata(), String.t()) :: {:ok, client()} | {:error, String.t()}
  def register(%Metadata{registration_endpoint: nil}, _redirect_uri),
    do: {:error, "server needs a pre-registered client; set oauth: [client_id: ...]"}

  def register(%Metadata{registration_endpoint: endpoint}, redirect_uri) do
    body =
      JSON.encode!(%{
        client_name: "Yach",
        redirect_uris: [redirect_uri],
        grant_types: ["authorization_code", "refresh_token"],
        response_types: ["code"],
        token_endpoint_auth_method: "none"
      })

    headers = [{"content-type", "application/json"}, {"accept", "application/json"}]

    with {:ok, %HTTPResponse{status: status, body: body}} when status in [200, 201] <-
           HTTP.request(:post, endpoint, body, headers),
         {:ok, %{"client_id" => id} = client} when is_binary(id) and id != "" <-
           JSON.decode(body) do
      secret = if is_binary(client["client_secret"]), do: client["client_secret"]

      method =
        secret &&
          Map.get(@auth_methods, client["token_endpoint_auth_method"], :client_secret_basic)

      {:ok, %{client_id: id, client_secret: secret, auth_method: method}}
    else
      {:ok, %HTTPResponse{status: status}} ->
        {:error, "client registration returned HTTP #{status}"}

      {:error, %{__exception__: true} = error} ->
        {:error, "client registration failed: #{Exception.message(error)}"}

      _invalid ->
        {:error, "client registration returned an invalid response"}
    end
  end

  @doc """
  Builds the authorization URL (PKCE S256, and `resource` and `scope` when
  given) and the session to hold until the callback. A metadata `resource` of
  nil (as for A2A agents) sends no resource indicator.
  """
  @spec authorize_url(metadata(), client(), String.t(), String.t() | nil) ::
          {:ok, String.t(), session()} | {:error, String.t()}
  def authorize_url(metadata, client, redirect_uri, scope) do
    params = indicator(metadata.resource) ++ if(scope, do: [scope: scope], else: [])

    config =
      assent(metadata.authorization_server, metadata.token_endpoint, client) ++
        [
          authorize_url: metadata.authorization_endpoint,
          redirect_uri: redirect_uri,
          code_verifier: true,
          authorization_params: params
        ]

    case OAuth2.authorize_url(config) do
      {:ok, %{url: url, session_params: %{state: state, code_verifier: verifier}}} ->
        {:ok, url,
         %{state: state, code_verifier: verifier, redirect_uri: redirect_uri, scope: scope}}

      {:error, _error} ->
        {:error, "could not build the authorization URL"}
    end
  end

  @doc """
  Exchanges the callback `params` for a token record. A denied consent is
  `:cancelled`; callback errors and a state mismatch fail before any request.
  """
  @spec exchange(metadata(), client(), session(), %{String.t() => String.t()}) ::
          {:ok, Yach.MCP.OAuth.Store.t()} | {:error, :cancelled | String.t()}
  def exchange(metadata, client, session, params) do
    with :ok <- callback_error(params),
         :ok <- check_state(session.state, params["state"]),
         {:ok, code} <- fetch_code(params) do
      base = %{
        resource: metadata.mcp_url,
        resource_indicator: metadata.resource,
        issuer: metadata.authorization_server,
        token_endpoint: metadata.token_endpoint,
        client_id: client.client_id,
        client_secret: client.client_secret,
        auth_method: client.auth_method,
        refresh_token: nil,
        scope: session.scope
      }

      grant =
        [
          code: code,
          redirect_uri: session.redirect_uri,
          code_verifier: session.code_verifier
        ] ++ indicator(metadata.resource)

      metadata.authorization_server
      |> assent(metadata.token_endpoint, client)
      |> OAuth2.grant_access_token("authorization_code", grant)
      |> token_record(base)
    end
  end

  @doc """
  Refreshes `record`, keeping its refresh token when the server does not rotate
  it. The refresh sends the record's `resource_indicator` (none when nil), or
  its `resource` for records stored before indicators were kept. A refresh the server refuses (`invalid_grant`, `invalid_client`) is
  `:rejected`: the stored credentials can no longer be used.
  """
  @spec refresh(Yach.MCP.OAuth.Store.t()) ::
          {:ok, Yach.MCP.OAuth.Store.t()} | {:error, :rejected | String.t()}
  def refresh(record) do
    client = Map.take(record, [:client_id, :client_secret, :auth_method])

    record.issuer
    |> assent(record.token_endpoint, client)
    |> OAuth2.refresh_access_token(
      %{"refresh_token" => record.refresh_token},
      record |> Map.get(:resource_indicator, record.resource) |> indicator()
    )
    |> case do
      {:error, %{response: %{body: %{"error" => code}}}}
      when code in ["invalid_grant", "invalid_client"] ->
        {:error, :rejected}

      result ->
        token_record(result, Map.delete(record, :access_token))
    end
  end

  defp indicator(nil), do: []
  defp indicator(resource), do: [resource: resource]

  defp callback_error(%{"error" => "access_denied"}), do: {:error, :cancelled}

  defp callback_error(%{"error" => code}),
    do: {:error, "authorization failed: #{code}"}

  defp callback_error(_params), do: :ok

  defp check_state(expected, given) when is_binary(given) do
    if Assent.constant_time_compare(expected, given),
      do: :ok,
      else: {:error, "callback state does not match the sign-in"}
  end

  defp check_state(_expected, _given), do: {:error, "callback is missing the state"}

  defp fetch_code(%{"code" => code}) when is_binary(code) and code != "", do: {:ok, code}
  defp fetch_code(_params), do: {:error, "callback is missing the authorization code"}

  defp token_record({:ok, %{"access_token" => token} = response}, base)
       when is_binary(token) and token != "" do
    {:ok,
     Map.merge(base, %{
       access_token: token,
       refresh_token: string(response["refresh_token"]) || base.refresh_token,
       expires_at: expires_at(response["expires_in"]),
       scope: string(response["scope"]) || base.scope
     })}
  end

  defp token_record({:ok, _response}, _base),
    do: {:error, "token response is missing access_token"}

  defp token_record({:error, error}, _base), do: {:error, token_error(error)}

  # Only standard OAuth error codes are shown; anything else a server puts in
  # `error` could carry a secret.
  @error_codes ~w(invalid_request invalid_client invalid_grant unauthorized_client
                  unsupported_grant_type invalid_scope invalid_target)

  defp token_error(%{response: %HTTPResponse{status: status, body: body}}) do
    case body do
      %{"error" => code} when code in @error_codes ->
        "token endpoint returned HTTP #{status}: #{code}"

      _other ->
        "token endpoint returned HTTP #{status}"
    end
  end

  defp token_error(_error), do: "token endpoint request failed"

  defp string(value) when is_binary(value) and value != "", do: value
  defp string(_value), do: nil

  defp expires_at(seconds) when is_integer(seconds) and seconds > 0,
    do: DateTime.add(DateTime.utc_now(), seconds)

  defp expires_at(_seconds), do: nil

  defp assent(issuer, token_endpoint, client) do
    [
      base_url: issuer,
      token_url: token_endpoint,
      client_id: client.client_id,
      client_secret: client.client_secret,
      client_authentication_method: client.auth_method,
      json_library: JSON,
      http_adapter: HTTP
    ]
  end

  defp checked({:ok, %Metadata{code_challenge_methods_supported: methods} = metadata}) do
    if "S256" in methods,
      do: {:ok, metadata},
      else: {:error, "authorization server does not support PKCE S256"}
  end

  defp checked({:error, %Error{reason: :metadata_not_found}}), do: {:error, @no_oauth}

  defp checked({:error, %Error{reason: reason}}),
    do: {:error, "OAuth discovery failed: #{reason}"}
end
