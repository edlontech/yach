defmodule Yach.A2A.OAuth do
  @moduledoc """
  OAuth for A2A agents, built on `Yach.MCP.OAuth`: the agent card says how to
  sign in, so the authorization metadata comes from it instead of MCP
  discovery. Every OAuth endpoint and metadata URL must be https, or http on
  loopback.

  The first scheme named in the card's `securityRequirements` that Yach can
  use decides: an `oauth2SecurityScheme` with an `authorizationCode` flow (its
  `oauth2MetadataUrl`, when given, adds the registration endpoint), or an
  `openIdConnectSecurityScheme`, whose discovery document gives the
  endpoints. Scopes are those the requirement lists. Tokens are kept per
  canonical JSON-RPC interface URL and sent without a resource indicator. A
  declaration with its own `authorization` header never uses OAuth.
  """

  alias Anubis.Client.Authorization.Metadata
  alias Assent.HTTPAdapter.HTTPResponse
  alias Yach.A2A.Client
  alias Yach.MCP.Config
  alias Yach.MCP.OAuth, as: MCPOAuth
  alias Yach.MCP.OAuth.HTTP

  @none "agent declares no supported OAuth scheme"

  @doc """
  The key under which the tokens for the agent at `interface` are kept, or
  `:none` when the agent is not signed in with OAuth.
  """
  @spec resource(Yach.A2A.Config.declaration(), map(), String.t()) ::
          {:ok, String.t()} | :none | {:error, String.t()}
  def resource(declaration, card, interface) do
    cond do
      authorization_header?(declaration) or schemes(card) == [] ->
        :none

      not secure?(interface) ->
        {:error, "agent asks for a sign-in over plain http; Yach will not send it a token"}

      true ->
        with {:error, _message} <- MCPOAuth.canonical(interface), do: :none
    end
  end

  @doc "Authorization metadata for signing in to the agent whose tokens live under `resource`."
  @spec metadata(map(), String.t()) ::
          {:ok, Yach.MCP.OAuth.Flow.metadata()} | {:error, String.t()}
  def metadata(card, resource) do
    case schemes(card) do
      [{scheme, scopes} | _] -> from_scheme(scheme, scopes, resource)
      [] -> {:error, @none}
    end
  end

  @doc "The `Yach.MCP.OAuth` sign-in target for an agent."
  @spec login_target(Yach.A2A.Config.declaration(), map()) ::
          {:ok, Yach.MCP.OAuth.target()} | {:error, String.t()}
  def login_target(declaration, card) do
    with {:ok, %{oauth_resource: resource}} when is_binary(resource) <-
           Client.target(declaration, card),
         {:ok, metadata} <- metadata(card, resource),
         {:ok, client_id} <- optional(declaration.oauth.client_id),
         {:ok, client_secret} <- optional(declaration.oauth.client_secret) do
      {:ok,
       %{
         id: declaration.id,
         resource: resource,
         client_id: client_id,
         client_secret: client_secret,
         metadata: metadata
       }}
    else
      {:ok, _target} -> {:error, "#{declaration.id} does not use OAuth"}
      {:error, message} -> {:error, message}
    end
  end

  # The usable schemes named by the card's requirements, in order, with the
  # scopes each requirement asks for.
  defp schemes(card) do
    schemes = if is_map(card["securitySchemes"]), do: card["securitySchemes"], else: %{}

    for %{"schemes" => %{} = named} <- List.wrap(card["securityRequirements"]),
        {name, requirement} <- named,
        scheme = usable(schemes[name]),
        scheme != nil,
        do: {scheme, scopes(requirement)}
  end

  defp usable(%{
         "oauth2SecurityScheme" =>
           %{"flows" => %{"authorizationCode" => %{"authorizationUrl" => a, "tokenUrl" => t}}} =
             scheme
       })
       when is_binary(a) and a != "" and is_binary(t) and t != "",
       do: {:oauth2, scheme["flows"]["authorizationCode"], scheme["oauth2MetadataUrl"]}

  defp usable(%{"openIdConnectSecurityScheme" => %{"openIdConnectUrl" => url}})
       when is_binary(url) and url != "",
       do: {:oidc, url}

  defp usable(_scheme), do: nil

  defp scopes(%{"list" => scopes}) when is_list(scopes), do: Enum.filter(scopes, &is_binary/1)
  defp scopes(_requirement), do: []

  defp from_scheme({:oauth2, flow, metadata_url}, scopes, resource) do
    with {:ok, server} <- server_metadata(metadata_url) do
      build(resource, scopes, %{
        "issuer" => server["issuer"],
        "authorization_endpoint" => flow["authorizationUrl"],
        "token_endpoint" => flow["tokenUrl"],
        "registration_endpoint" => server["registration_endpoint"]
      })
    end
  end

  defp from_scheme({:oidc, url}, scopes, resource) do
    case fetch_json(url) do
      {:ok, %{"authorization_endpoint" => a, "token_endpoint" => t} = doc}
      when is_binary(a) and is_binary(t) ->
        build(resource, scopes, doc)

      {:ok, _incomplete} ->
        {:error, "OpenID Connect discovery lacks its endpoints"}

      {:error, message} ->
        {:error, message}
    end
  end

  defp server_metadata(nil), do: {:ok, %{}}
  defp server_metadata(url) when is_binary(url), do: fetch_json(url)
  defp server_metadata(_url), do: {:error, "invalid oauth2MetadataUrl"}

  # Errors never name a metadata URL: a card may have put a credential in it.
  # Every endpoint that sees a client secret, code or token must be https
  # (or http on loopback, for local agents).
  defp build(resource, scopes, doc) do
    required = [doc["authorization_endpoint"], doc["token_endpoint"]]
    registration = doc["registration_endpoint"]

    if Enum.all?(required, &(is_binary(&1) and secure?(&1))) and
         (is_nil(registration) or (is_binary(registration) and secure?(registration))),
       do: {:ok, metadata(resource, scopes, doc)},
       else: {:error, "agent's OAuth endpoints must use https"}
  end

  defp metadata(resource, scopes, doc) do
    token = doc["token_endpoint"]

    %Metadata{
      mcp_url: resource,
      resource: nil,
      resource_metadata_uri: nil,
      authorization_server: text(doc["issuer"]) || origin(token),
      authorization_endpoint: doc["authorization_endpoint"],
      token_endpoint: token,
      registration_endpoint: text(doc["registration_endpoint"]),
      scopes_supported: scopes,
      code_challenge_methods_supported: ["S256"]
    }
  end

  defp fetch_json(url) do
    if secure?(url), do: get_json(url), else: {:error, "OAuth metadata must use https"}
  end

  defp get_json(url) do
    case HTTP.request(:get, url, nil, [{"accept", "application/json"}]) do
      {:ok, %HTTPResponse{status: 200, body: body}} ->
        case JSON.decode(body) do
          {:ok, %{} = doc} -> {:ok, doc}
          _other -> {:error, "invalid OAuth metadata"}
        end

      {:ok, %HTTPResponse{status: status}} ->
        {:error, "OAuth metadata returned HTTP #{status}"}

      {:error, _error} ->
        {:error, "could not fetch OAuth metadata"}
    end
  end

  defp secure?(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host} when host not in [nil, ""] -> true
      %URI{scheme: "http", host: host} -> host in ["localhost", "127.0.0.1", "::1"]
      _other -> false
    end
  end

  defp authorization_header?(declaration),
    do: Enum.any?(Map.keys(declaration.headers), &(String.downcase(&1) == "authorization"))

  defp optional(nil), do: {:ok, nil}
  defp optional(value), do: Config.resolve(value)

  defp text(value) when is_binary(value) and value != "", do: value
  defp text(_value), do: nil

  defp origin(url) do
    uri = URI.parse(url)
    URI.to_string(%URI{scheme: uri.scheme, host: uri.host, port: uri.port})
  end
end
