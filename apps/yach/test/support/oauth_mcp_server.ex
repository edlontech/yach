defmodule Yach.Test.OAuthMCP do
  @moduledoc """
  A loopback MCP server protected by OAuth, for end-to-end tests.

  `start!/1` serves, on `127.0.0.1` and a free port, protected-resource and
  authorization-server metadata, dynamic client registration, an authorize
  endpoint that approves at once by redirecting to the client, a token
  endpoint (PKCE and `resource` checked, rotating refresh tokens) and `/mcp`,
  an `Anubis.Server` with one `echo` tool that requires the current bearer
  token. `fail_next_calls/2` makes the next `tools/call` requests answer 401.
  """

  defmodule Echo do
    @moduledoc "Echoes the given text."
    use Anubis.Server.Component, type: :tool, name: "echo"

    alias Anubis.Server.Response

    schema do
      field(:text, :string, required: true)
    end

    @impl true
    def execute(%{text: text}, frame),
      do: {:reply, Response.text(Response.tool(), "echo: " <> text), frame}
  end

  defmodule Server do
    @moduledoc false
    use Anubis.Server, name: "oauth-test", version: "1.0.0", capabilities: [:tools]

    component(Yach.Test.OAuthMCP.Echo)
  end

  defmodule Router do
    @moduledoc false
    use Plug.Router

    alias Anubis.Server.Transport.StreamableHTTP.Plug, as: StreamablePlug
    alias Plug.Conn.Query
    alias Yach.Test.OAuthMCP

    plug(:match)
    plug(:dispatch)

    get "/.well-known/oauth-protected-resource/mcp" do
      base = OAuthMCP.get(:base)
      json(conn, 200, %{resource: base <> "/mcp", authorization_servers: [base]})
    end

    get "/.well-known/oauth-authorization-server" do
      base = OAuthMCP.get(:base)

      json(conn, 200, %{
        issuer: base,
        authorization_endpoint: base <> "/authorize",
        token_endpoint: base <> "/token",
        registration_endpoint: base <> "/register",
        response_types_supported: ["code"],
        code_challenge_methods_supported: ["S256"]
      })
    end

    post "/register" do
      json(conn, 201, %{client_id: "e2e-client"})
    end

    get "/authorize" do
      params = Query.decode(conn.query_string)
      base = OAuthMCP.get(:base)

      if params["code_challenge_method"] == "S256" and params["resource"] == base <> "/mcp" do
        code = OAuthMCP.token()
        OAuthMCP.update(&Map.put(&1, {:code, code}, params["code_challenge"]))

        location =
          params["redirect_uri"] <> "?" <> URI.encode_query(code: code, state: params["state"])

        conn |> put_resp_header("location", location) |> send_resp(302, "")
      else
        send_resp(conn, 400, "bad authorize request")
      end
    end

    post "/token" do
      {:ok, body, conn} = read_body(conn)
      params = URI.decode_query(body)

      if params["resource"] == OAuthMCP.get(:base) <> "/mcp",
        do: grant(conn, params),
        else: json(conn, 400, %{error: "invalid_target"})
    end

    match "/mcp" do
      {:ok, body, conn} = read_body(conn)
      message = if body == "", do: %{}, else: JSON.decode!(body)
      conn = %{conn | body_params: message}

      if authorized?(conn, message) do
        opts = StreamablePlug.init(server: Server)
        StreamablePlug.call(conn, opts)
      else
        metadata = OAuthMCP.get(:base) <> "/.well-known/oauth-protected-resource/mcp"

        conn
        |> put_resp_header("www-authenticate", ~s|Bearer resource_metadata="#{metadata}"|)
        |> send_resp(401, "")
      end
    end

    defp grant(conn, %{"grant_type" => "authorization_code"} = params) do
      challenge = OAuthMCP.get({:code, params["code"]})

      verified =
        Base.url_encode64(:crypto.hash(:sha256, params["code_verifier"] || ""), padding: false)

      if challenge && challenge == verified,
        do: issue(conn),
        else: json(conn, 400, %{error: "invalid_grant"})
    end

    defp grant(conn, %{"grant_type" => "refresh_token", "refresh_token" => token}) do
      if token == OAuthMCP.get(:refresh_token) do
        OAuthMCP.update(&Map.update(&1, :refreshes, 1, fn n -> n + 1 end))
        issue(conn)
      else
        json(conn, 400, %{error: "invalid_grant"})
      end
    end

    defp issue(conn) do
      access = OAuthMCP.token()
      refresh = OAuthMCP.token()
      OAuthMCP.update(&Map.merge(&1, %{access_token: access, refresh_token: refresh}))

      json(conn, 200, %{
        access_token: access,
        token_type: "Bearer",
        expires_in: 3600,
        refresh_token: refresh
      })
    end

    defp authorized?(conn, message) do
      bearer = get_req_header(conn, "authorization") == ["Bearer #{OAuthMCP.get(:access_token)}"]
      bearer and not (message["method"] == "tools/call" and OAuthMCP.take_failure())
    end

    defp json(conn, status, body) do
      conn |> put_resp_content_type("application/json") |> send_resp(status, JSON.encode!(body))
    end
  end

  @doc "Starts the server under the test supervisor; returns its MCP URL."
  @spec start!() :: String.t()
  def start! do
    {:ok, _apps} = Application.ensure_all_started(:bandit)
    state = fn -> %{access_token: nil, failures: 0} end

    ExUnit.Callbacks.start_supervised!(%{
      id: __MODULE__,
      start: {Agent, :start_link, [state, [name: __MODULE__]]}
    })

    ExUnit.Callbacks.start_supervised!({Server, transport: {:streamable_http, start: true}})

    bandit =
      ExUnit.Callbacks.start_supervised!(
        {Bandit, plug: Router, ip: :loopback, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    update(&Map.put(&1, :base, "http://127.0.0.1:#{port}"))
    "http://127.0.0.1:#{port}/mcp"
  end

  @doc "Makes the next `count` `tools/call` requests answer 401."
  @spec fail_next_calls(non_neg_integer()) :: :ok
  def fail_next_calls(count), do: update(&Map.put(&1, :failures, count))

  @doc "How many refresh grants were served."
  @spec refreshes() :: non_neg_integer()
  def refreshes, do: get(:refreshes) || 0

  @doc false
  def get(key), do: Agent.get(__MODULE__, &Map.get(&1, key))

  @doc false
  def update(fun), do: Agent.update(__MODULE__, fun)

  @doc false
  def take_failure do
    Agent.get_and_update(__MODULE__, fn
      %{failures: n} = state when n > 0 -> {true, %{state | failures: n - 1}}
      state -> {false, state}
    end)
  end

  @doc false
  def token, do: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
end
