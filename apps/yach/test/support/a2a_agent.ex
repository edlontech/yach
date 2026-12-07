defmodule Yach.Test.A2AAgent do
  @moduledoc """
  A loopback A2A 1.0 agent for tests.

  `start!/2` serves, on `127.0.0.1` and a free port, an agent card at
  `/.well-known/agent-card.json` and JSON-RPC at `/rpc`. Every JSON-RPC
  request is recorded and passed to `handler`, which answers with:

    * `{:result, map}`: a JSON-RPC result,
    * `{:error, code, message}`: a JSON-RPC error,
    * `{:json, map}`: a whole JSON-RPC response sent as is,
    * `{:http, status}`: a bare HTTP status,
    * `{:sse, chunks}`: an event stream; each chunk is a binary sent as is,
      `{:event, stream_response}` framed as one SSE event, or `{:sleep, ms}`,
    * `:hang`: no answer for 3 s.

  Option `card:` replaces the default card (a function of the base URL or a
  map); `card_status:` makes the card answer with that HTTP status and
  `card_delay:` delays it by that many milliseconds.

  With `oauth: true` the card asks for an OAuth2 authorization-code sign-in
  (scope `agent.read`) whose metadata, client registration, authorize and
  token endpoints this agent serves; the authorize endpoint approves at once
  and refuses a resource indicator. JSON-RPC then needs the current bearer
  token; `fail_next/2` makes the next requests answer 401 regardless.
  `api_key:` also accepts that value in `x-api-key` instead of a token.
  """
  @behaviour Plug

  import Plug.Conn

  @doc "Starts the agent under the test supervisor."
  @spec start!((map() -> term()), keyword()) :: %{url: String.t(), rpc: String.t(), agent: pid()}
  def start!(handler, opts \\ []) do
    {:ok, _apps} = Application.ensure_all_started(:bandit)
    id = System.unique_integer([:positive])

    agent =
      ExUnit.Callbacks.start_supervised!(%{
        id: {__MODULE__, :state, id},
        start:
          {Agent, :start_link,
           [fn -> %{requests: [], base: nil, token: nil, refreshes: 0, failures: 0} end]}
      })

    plug_opts = %{agent: agent, handler: handler, opts: opts}

    bandit =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec(
          {Bandit, plug: {__MODULE__, plug_opts}, ip: :loopback, port: 0, startup_log: false},
          id: {__MODULE__, :bandit, id}
        )
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    base = "http://127.0.0.1:#{port}"
    Agent.update(agent, &%{&1 | base: base})
    %{url: base, rpc: base <> "/rpc", agent: agent}
  end

  @doc "The JSON-RPC requests received so far, oldest first."
  @spec requests(%{agent: pid()}) :: [%{method: String.t(), params: map(), headers: map()}]
  def requests(%{agent: agent}), do: agent |> Agent.get(& &1.requests) |> Enum.reverse()

  @doc "Makes the next `count` JSON-RPC requests answer 401."
  @spec fail_next(%{agent: pid()}, non_neg_integer()) :: :ok
  def fail_next(%{agent: agent}, count), do: Agent.update(agent, &%{&1 | failures: count})

  @doc "How many refresh grants were served."
  @spec refreshes(%{agent: pid()}) :: non_neg_integer()
  def refreshes(%{agent: agent}), do: Agent.get(agent, & &1.refreshes)

  @doc "The default card of an agent at `base`."
  @spec card(String.t()) :: map()
  def card(base) do
    %{
      "name" => "Test Agent",
      "description" => "Answers tests",
      "version" => "1.0.0",
      "supportedInterfaces" => [
        %{"url" => base <> "/rpc", "protocolBinding" => "JSONRPC", "protocolVersion" => "1.0"}
      ],
      "capabilities" => %{"streaming" => true},
      "skills" => [%{"id" => "echo", "name" => "Echo", "description" => "Echoes"}]
    }
  end

  @doc "One SSE event carrying `result` as a JSON-RPC response."
  @spec frame(map()) :: String.t()
  def frame(result),
    do: "data: " <> JSON.encode!(%{"jsonrpc" => "2.0", "id" => 1, "result" => result}) <> "\n\n"

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%{method: "GET", request_path: "/.well-known/agent-card.json"} = conn, state) do
    base = Agent.get(state.agent, & &1.base)
    Process.sleep(Keyword.get(state.opts, :card_delay, 0))

    case Keyword.get(state.opts, :card_status) do
      nil ->
        card =
          case Keyword.get(state.opts, :card, &card/1) do
            fun when is_function(fun, 1) -> fun.(base)
            map -> map
          end

        json(conn, 200, if(state.opts[:oauth], do: with_oauth(card, base), else: card))

      status ->
        send_resp(conn, status, "")
    end
  end

  def call(
        %{method: "GET", request_path: "/.well-known/oauth-authorization-server"} = conn,
        state
      ) do
    base = Agent.get(state.agent, & &1.base)

    json(conn, 200, %{
      "issuer" => base,
      "authorization_endpoint" => base <> "/authorize",
      "token_endpoint" => base <> "/token",
      "registration_endpoint" => base <> "/register",
      "code_challenge_methods_supported" => ["S256"]
    })
  end

  def call(%{method: "POST", request_path: "/register"} = conn, _state),
    do: json(conn, 201, %{"client_id" => "a2a-client"})

  def call(%{method: "GET", request_path: "/authorize"} = conn, _state) do
    params = URI.decode_query(conn.query_string)

    if params["code_challenge_method"] == "S256" and not Map.has_key?(params, "resource") and
         params["scope"] == "agent.read" do
      location =
        params["redirect_uri"] <> "?" <> URI.encode_query(code: "code-1", state: params["state"])

      conn |> put_resp_header("location", location) |> send_resp(302, "")
    else
      send_resp(conn, 400, "bad authorize request")
    end
  end

  def call(%{method: "POST", request_path: "/token"} = conn, state) do
    {:ok, body, conn} = read_body(conn)
    params = URI.decode_query(body)

    cond do
      Map.has_key?(params, "resource") ->
        json(conn, 400, %{"error" => "invalid_target"})

      params["grant_type"] == "authorization_code" and is_binary(params["code_verifier"]) ->
        grant(conn, state, 0)

      params["grant_type"] == "refresh_token" ->
        grant(conn, state, 1)

      true ->
        json(conn, 400, %{"error" => "invalid_grant"})
    end
  end

  def call(%{method: "POST", request_path: "/rpc"} = conn, %{opts: opts} = state) do
    if opts[:oauth] && not authorized?(conn, state),
      do: send_resp(conn, 401, ""),
      else: rpc(conn, state)
  end

  def call(conn, _state), do: send_resp(conn, 404, "")

  defp rpc(conn, state) do
    {:ok, body, conn} = read_body(conn)
    request = JSON.decode!(body)

    entry = %{
      method: request["method"],
      params: request["params"],
      headers: Map.new(conn.req_headers)
    }

    Agent.update(state.agent, &%{&1 | requests: [entry | &1.requests]})
    reply(conn, request["id"], state.handler.(entry))
  end

  defp authorized?(conn, state) do
    Agent.get_and_update(state.agent, fn
      %{failures: n} = agent when n > 0 ->
        {false, %{agent | failures: n - 1}}

      agent ->
        key = state.opts[:api_key]

        {(get_req_header(conn, "authorization") == ["Bearer #{agent.token}"] and
            agent.token != nil) or (key != nil and get_req_header(conn, "x-api-key") == [key]),
         agent}
    end)
  end

  defp grant(conn, state, refresh) do
    token = "at-" <> Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
    Agent.update(state.agent, &%{&1 | token: token, refreshes: &1.refreshes + refresh})

    json(conn, 200, %{
      "access_token" => token,
      "token_type" => "Bearer",
      "expires_in" => 3600,
      "refresh_token" => "rt-#{System.unique_integer([:positive])}"
    })
  end

  defp with_oauth(card, base) do
    Map.merge(card, %{
      "securitySchemes" => %{
        "login" => %{
          "oauth2SecurityScheme" => %{
            "flows" => %{
              "authorizationCode" => %{
                "authorizationUrl" => base <> "/authorize",
                "tokenUrl" => base <> "/token",
                "scopes" => %{"agent.read" => "Read"}
              }
            },
            "oauth2MetadataUrl" => base <> "/.well-known/oauth-authorization-server"
          }
        }
      },
      "securityRequirements" => [%{"schemes" => %{"login" => %{"list" => ["agent.read"]}}}]
    })
  end

  defp reply(conn, id, {:result, result}),
    do: json(conn, 200, %{"jsonrpc" => "2.0", "id" => id, "result" => result})

  defp reply(conn, id, {:error, code, message}),
    do:
      json(conn, 200, %{
        "jsonrpc" => "2.0",
        "id" => id,
        "error" => %{"code" => code, "message" => message}
      })

  defp reply(conn, _id, {:json, body}), do: json(conn, 200, body)

  defp reply(conn, _id, {:http, status}), do: send_resp(conn, status, "")

  defp reply(conn, _id, {:sse, chunks}) do
    conn =
      conn
      |> put_resp_content_type("text/event-stream")
      |> send_chunked(200)

    # A client that hangs up (say at its deadline) just ends the stream.
    Enum.reduce_while(chunks, conn, fn
      {:sleep, ms}, conn ->
        Process.sleep(ms)
        {:cont, conn}

      {:event, result}, conn ->
        send_chunk(conn, frame(result))

      binary, conn ->
        send_chunk(conn, binary)
    end)
  end

  defp reply(conn, _id, :hang) do
    Process.sleep(3_000)
    send_resp(conn, 504, "")
  end

  defp send_chunk(conn, data) do
    case chunk(conn, data) do
      {:ok, conn} -> {:cont, conn}
      {:error, _closed} -> {:halt, conn}
    end
  end

  defp json(conn, status, body) do
    conn |> put_resp_content_type("application/json") |> send_resp(status, JSON.encode!(body))
  end
end
