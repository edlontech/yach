defmodule Yach.Auth.Claude.OAuth do
  @moduledoc """
  The Claude Pro/Max OAuth client Claude Code uses: an authorization code
  flow with PKCE, token refresh, and the account profile.

  The client id, endpoints and scopes are Claude Code's. Anthropic accepts
  any loopback port on `http://localhost:<port>/callback`. Token requests go
  through `Yach.MCP.OAuth.HTTP`, which never follows redirects and gives up
  after 10 seconds, so a refresh finishes inside its lease.
  """

  alias Sycophant.Error.Invalid.OAuthFailed
  alias Sycophant.OAuth.Credential
  alias Yach.MCP.OAuth.HTTP

  @client_id "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
  @authorize_url "https://claude.ai/oauth/authorize"
  @token_url "https://platform.claude.com/v1/oauth/token"
  @profile_url "https://api.anthropic.com/api/oauth/profile"
  @issuer "https://claude.ai"
  @scopes ~w(org:create_api_key user:profile user:inference user:sessions:claude_code user:mcp_servers user:file_upload)
  @json [{"content-type", "application/json"}, {"accept", "application/json"}]

  @typedoc "What to hold between `authorize_url/1` and `exchange/2`."
  @type session :: %{state: String.t(), verifier: String.t(), redirect_uri: String.t()}

  @typedoc """
  The account behind a login, from Claude Code's profile endpoint. The
  endpoint is undocumented, so any field may be nil.
  """
  @type profile :: %{
          email: String.t() | nil,
          organization_name: String.t() | nil,
          organization_type: String.t() | nil,
          rate_limit_tier: String.t() | nil,
          seat_tier: String.t() | nil,
          subscription_status: String.t() | nil,
          extra_usage?: boolean() | nil
        }

  @doc "Builds the authorization URL for `redirect_uri` and the session to hold until the callback."
  @spec authorize_url(String.t()) :: {String.t(), session()}
  def authorize_url(redirect_uri) do
    session = %{state: random(), verifier: random(), redirect_uri: redirect_uri}
    challenge = Base.url_encode64(:crypto.hash(:sha256, session.verifier), padding: false)

    query =
      URI.encode_query(
        code: "true",
        client_id: @client_id,
        response_type: "code",
        redirect_uri: redirect_uri,
        scope: Enum.join(@scopes, " "),
        code_challenge: challenge,
        code_challenge_method: "S256",
        state: session.state
      )

    {@authorize_url <> "?" <> query, session}
  end

  @doc """
  Exchanges the callback params for a credential. Rejects a callback error,
  a missing code and a state that does not match the session before any
  request.
  """
  @spec exchange(session(), %{String.t() => String.t()}) ::
          {:ok, Credential.t()} | {:error, Splode.Error.t()}
  def exchange(_session, %{"error" => code} = params),
    do: {:error, OAuthFailed.exception(reason: params["error_description"] || code, code: code)}

  def exchange(session, %{"code" => code, "state" => state})
      when is_binary(code) and code != "" and is_binary(state) do
    if byte_size(state) == byte_size(session.state) and :crypto.hash_equals(state, session.state) do
      grant(
        %{
          grant_type: "authorization_code",
          client_id: @client_id,
          code: code,
          state: state,
          redirect_uri: session.redirect_uri,
          code_verifier: session.verifier
        },
        nil
      )
    else
      {:error, OAuthFailed.exception(reason: "callback state does not match the session")}
    end
  end

  def exchange(_session, _params),
    do: {:error, OAuthFailed.exception(reason: "callback is missing the code or state")}

  @doc "Refreshes a credential; a response without a new refresh token keeps the old one."
  @spec refresh(Credential.t()) :: {:ok, Credential.t()} | {:error, Splode.Error.t()}
  def refresh(%Credential{} = credential) do
    grant(
      %{
        grant_type: "refresh_token",
        client_id: @client_id,
        refresh_token: credential.refresh_token
      },
      credential
    )
  end

  @doc "Looks up the account behind an access token. Never raises."
  @spec profile(String.t()) :: {:ok, profile()} | {:error, String.t()}
  def profile(token) do
    headers = [{"authorization", "Bearer " <> token}, {"anthropic-beta", "oauth-2025-04-20"}]

    case HTTP.request(:get, @profile_url, nil, headers) do
      {:ok, %{status: 200, body: body}} ->
        case JSON.decode(body) do
          {:ok, %{} = data} -> {:ok, parse_profile(data)}
          _other -> {:error, "unexpected response"}
        end

      {:ok, %{status: status}} ->
        {:error, "HTTP #{status}"}

      {:error, error} ->
        {:error, describe(error)}
    end
  end

  defp grant(params, previous) do
    case HTTP.request(:post, @token_url, JSON.encode!(params), @json) do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        with {:ok, %{} = token} <- JSON.decode(body),
             {:ok, credential} <- credential(token, previous) do
          {:ok, credential}
        else
          {:error, %OAuthFailed{}} = error -> error
          _other -> {:error, OAuthFailed.exception(reason: "malformed token response")}
        end

      {:ok, %{status: status, body: body}} ->
        {:error, endpoint_error(status, body)}

      {:error, error} ->
        {:error, OAuthFailed.exception(reason: describe(error))}
    end
  end

  defp credential(%{"access_token" => access, "expires_in" => expires_in} = token, previous)
       when is_binary(access) and is_integer(expires_in) do
    refresh = token["refresh_token"] || (previous && previous.refresh_token)
    {subject, email} = identity(token["account"], previous)
    now = DateTime.utc_now(:second)

    if is_binary(refresh) do
      {:ok,
       %Credential{
         access_token: access,
         refresh_token: refresh,
         id_token: "",
         token_type: token["token_type"] || "Bearer",
         client_id: @client_id,
         issuer: @issuer,
         subject: subject,
         email: email,
         scopes: scopes(token["scope"], previous),
         expires_at: DateTime.add(now, expires_in),
         obtained_at: now
       }}
    else
      {:error, OAuthFailed.exception(reason: "token response is missing refresh_token")}
    end
  end

  defp credential(_token, _previous),
    do: {:error, OAuthFailed.exception(reason: "token response is missing access_token")}

  defp identity(%{} = account, previous) do
    {account["uuid"] || (previous && previous.subject) || "",
     account["email_address"] || (previous && previous.email)}
  end

  defp identity(_account, previous), do: identity(%{}, previous)

  defp scopes(scope, _previous) when is_binary(scope), do: String.split(scope)
  defp scopes(_scope, %Credential{scopes: scopes}), do: scopes
  defp scopes(_scope, nil), do: @scopes

  defp endpoint_error(status, body) do
    {code, description} =
      case JSON.decode(body) do
        {:ok, %{"error" => code} = data} when is_binary(code) -> {code, data["error_description"]}
        _other -> {nil, nil}
      end

    detail = if is_binary(description), do: ": #{description}", else: ""
    OAuthFailed.exception(reason: "OAuth endpoint returned HTTP #{status}#{detail}", code: code)
  end

  defp parse_profile(data) do
    account = if is_map(data["account"]), do: data["account"], else: %{}
    org = if is_map(data["organization"]), do: data["organization"], else: %{}

    %{
      email: string(account["email"]),
      organization_name: string(org["name"]),
      organization_type: string(org["organization_type"]),
      rate_limit_tier: string(org["rate_limit_tier"]),
      seat_tier: string(org["seat_tier"]),
      subscription_status: string(org["subscription_status"]),
      extra_usage?:
        if(is_boolean(org["has_extra_usage_enabled"]), do: org["has_extra_usage_enabled"])
    }
  end

  defp string(value) when is_binary(value), do: value
  defp string(_value), do: nil

  defp describe(error) when is_exception(error), do: Exception.message(error)
  defp describe(error), do: inspect(error)

  defp random, do: 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
end
