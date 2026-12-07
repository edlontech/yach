defmodule Yach.Test.A2AAgent do
  @moduledoc """
  A loopback A2A 1.0 agent for tests.

  `start!/2` serves, on `127.0.0.1` and a free port, an agent card at
  `/.well-known/agent-card.json` and JSON-RPC at `/rpc`. Every JSON-RPC
  request is recorded and passed to `handler`, which answers with:

    * `{:result, map}`: a JSON-RPC result,
    * `{:error, code, message}`: a JSON-RPC error,
    * `{:http, status}`: a bare HTTP status,
    * `{:sse, chunks}`: an event stream; each chunk is a binary sent as is,
      `{:event, stream_response}` framed as one SSE event, or `{:sleep, ms}`,
    * `:hang`: no answer for 3 s.

  Option `card:` replaces the default card (a function of the base URL or a
  map); `card_status:` makes the card answer with that HTTP status and
  `card_delay:` delays it by that many milliseconds.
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
        start: {Agent, :start_link, [fn -> %{requests: [], base: nil} end]}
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

        json(conn, 200, card)

      status ->
        send_resp(conn, status, "")
    end
  end

  def call(%{method: "POST", request_path: "/rpc"} = conn, state) do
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

  def call(conn, _state), do: send_resp(conn, 404, "")

  defp reply(conn, id, {:result, result}),
    do: json(conn, 200, %{"jsonrpc" => "2.0", "id" => id, "result" => result})

  defp reply(conn, id, {:error, code, message}),
    do:
      json(conn, 200, %{
        "jsonrpc" => "2.0",
        "id" => id,
        "error" => %{"code" => code, "message" => message}
      })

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
