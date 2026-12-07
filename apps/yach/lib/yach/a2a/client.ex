defmodule Yach.A2A.Client do
  @moduledoc """
  A stateless client for remote A2A 1.0 agents over the JSON-RPC binding.

  `card/2` fetches an agent card, `target/2` picks the card's first JSON-RPC
  1.x interface, and `send_message/3`, `stream_message/4`, `get_task/3` and
  `cancel_task/3` call `SendMessage`, `SendStreamingMessage`, `GetTask` and
  `CancelTask`. Every request carries `A2A-Version: 1.0` and goes through the
  `Yach.MCP.Quiver` pool. Network calls take a `deadline_ms:` option, a
  monotonic time in milliseconds that no call outlives.

  An interface on another origin than the configured URL is refused, so a
  card cannot redirect our headers elsewhere, unless the declaration sets
  `cross_origin: true`. Results stay plain decoded maps. Errors are short
  strings that never carry header values.
  """

  alias Yach.A2A.Render
  alias Yach.MCP.Config

  @type target :: %{
          url: String.t(),
          headers: [{String.t(), String.t()}],
          oauth_resource: String.t() | nil
        }
  @type state :: {:task, map()} | {:message, map()}

  @pool Yach.MCP.Quiver
  @card_timeout 10_000
  @body_limit 8_000_000
  @reserved ["a2a-version", "content-type", "accept"]
  @errors %{
    -32_001 => "TaskNotFoundError",
    -32_002 => "TaskNotCancelableError",
    -32_003 => "PushNotificationNotSupportedError",
    -32_004 => "UnsupportedOperationError",
    -32_005 => "ContentTypeNotSupportedError",
    -32_006 => "InvalidAgentResponseError",
    -32_007 => "ExtendedAgentCardNotConfiguredError",
    -32_008 => "ExtensionSupportRequiredError",
    -32_009 => "VersionNotSupportedError"
  }

  @doc """
  Fetches an agent card. `url` is the agent's origin, whose card is at
  `/.well-known/agent-card.json`, or the full URL of a card ending in `.json`.
  The fetch ends at `deadline_ms:` or after 10 s, whichever comes first.
  """
  @spec card(String.t(), [{String.t(), String.t()}], keyword()) ::
          {:ok, map()} | {:error, String.t()}
  def card(url, headers, opts \\ []) do
    deadline = min(Keyword.get(opts, :deadline_ms, :infinity), now() + @card_timeout)
    with {:ok, card_url} <- card_url(url), do: fetch_card(card_url, headers, deadline)
  end

  defp fetch_card(url, headers, deadline) do
    fetch = fn _progress -> fetch(:get, url, headers, "application/json", nil, deadline) end

    case bounded(fetch, deadline) do
      {{:ok, 200, body}, _last} ->
        with {:ok, card} <- decode_card(body), do: {:ok, scrub_card(card, headers)}

      {{:ok, status, _body}, _last} ->
        {:error, "agent card returned HTTP #{status}"}

      {{:error, reason}, _last} ->
        {:error, redact("could not fetch the agent card: #{reason}", headers)}

      {:timeout, _last} ->
        {:error, "could not fetch the agent card: timed out"}
    end
  end

  defp decode_card(body) do
    case JSON.decode(body) do
      {:ok, %{} = card} -> if card?(card), do: {:ok, card}, else: {:error, "invalid agent card"}
      _other -> {:error, "invalid agent card"}
    end
  end

  # The fields Yach shows must be text: a card is rendered into model text.
  defp card?(%{"name" => name} = card) when is_binary(name),
    do:
      optional_text?(card["description"]) and list_of?(card["skills"], &skill?/1) and
        capabilities?(card["capabilities"])

  defp card?(_card), do: false

  defp capabilities?(nil), do: true

  defp capabilities?(%{} = capabilities),
    do: Map.get(capabilities, "streaming", false) in [true, false]

  defp capabilities?(_capabilities), do: false

  defp skill?(%{} = skill) do
    Enum.all?(["id", "name", "description"], &optional_text?(skill[&1])) and
      list_of?(skill["tags"], &is_binary/1) and list_of?(skill["examples"], &is_binary/1)
  end

  defp skill?(_skill), do: false

  defp list_of?(nil, _valid?), do: true
  defp list_of?(list, valid?) when is_list(list), do: Enum.all?(list, valid?)
  defp list_of?(_value, _valid?), do: false

  defp optional_text?(value), do: is_nil(value) or is_binary(value)

  @doc """
  Fetches the card of the agent `declaration` names, with its configured
  headers (sent only to the configured URL). Takes `deadline_ms:` as `card/3`.
  """
  @spec discover(Yach.A2A.Config.declaration(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def discover(declaration, opts) do
    with {:ok, url} <- Config.resolve(declaration.url),
         {:ok, headers} <- headers(declaration.headers),
         do: card(url, headers, opts)
  end

  @doc """
  The JSON-RPC target for `declaration`: the card's first interface with
  binding `JSONRPC` and protocol version 1.x, with the declaration's headers
  resolved. `oauth_resource` is where its OAuth tokens are kept when the card
  asks for OAuth (`Yach.A2A.OAuth.resource/3`), nil otherwise.
  """
  @spec target(Yach.A2A.Config.declaration(), map()) :: {:ok, target()} | {:error, String.t()}
  def target(declaration, card) do
    with {:ok, url} <- Config.resolve(declaration.url),
         {:ok, interface} <- interface(card),
         :ok <- same_origin(url, interface, declaration.cross_origin),
         {:ok, headers} <- headers(declaration.headers) do
      case Yach.A2A.OAuth.resource(declaration, card, interface) do
        {:ok, resource} -> {:ok, %{url: interface, headers: headers, oauth_resource: resource}}
        :none -> {:ok, %{url: interface, headers: headers, oauth_resource: nil}}
        {:error, message} -> {:error, message}
      end
    end
  end

  @doc """
  Sends `message` with `SendMessage` and waits for the agent's answer.
  `return_immediately: true` asks the agent to answer before the task ends.
  """
  @spec send_message(target(), map(), keyword()) ::
          {:ok, state()} | {:error, :needs_auth | String.t()}
  def send_message(target, message, opts) do
    params = send_params(message, Keyword.get(opts, :return_immediately, false))

    with {:ok, result} <- call(target, "SendMessage", params, opts), do: reply_state(result)
  end

  defp reply_state(%{"task" => task}),
    do: if(task?(task), do: {:ok, {:task, task}}, else: invalid_task())

  defp reply_state(%{"message" => %{} = message}), do: {:ok, {:message, message}}
  defp reply_state(_other), do: {:error, "agent returned neither a task nor a message"}

  @doc """
  Sends `message` with `SendStreamingMessage` and follows the stream until a
  final or interrupted state, the end of the stream or the deadline.
  `on_event` gets each well-formed `StreamResponse` in order, in a separate
  process linked to the caller, so it must not link to processes that may
  crash.

  Returns the last task or message with whether the stream ended before a
  final or interrupted state. A JSON-RPC error in the stream is an error; a
  stream that breaks or times out after a first event returns what it had.
  Errors never contain the target's header values, even when the agent
  echoes them.
  """
  @spec stream_message(target(), map(), (map() -> any()), keyword()) ::
          {:ok, state(), boolean()} | {:error, :needs_auth | String.t()}
  def stream_message(target, message, on_event, opts) do
    deadline = Keyword.fetch!(opts, :deadline_ms)
    params = send_params(message, false)

    authorized(target, deadline, &stream_once(target.url, &1, &2, params, on_event, deadline))
  end

  # `secret` holds every credential sent so far, scrubbed from all output.
  defp stream_once(url, headers, secret, params, on_event, deadline) do
    run = fn progress ->
      report = fn state, event ->
        progress.(state)
        on_event.(scrub(event, secret))
      end

      stream(url, headers, params, report, deadline)
    end

    case bounded(run, deadline) do
      {:unauthorized, nil} -> :unauthorized
      {{:ok, state}, _last} -> {:ok, scrub(state, secret), not settled?(state)}
      {{:rpc_error, message}, _last} -> {:error, redact(message, secret)}
      {{:error, reason}, nil} -> {:error, redact(reason, secret)}
      {:timeout, nil} -> {:error, "timed out waiting for the agent"}
      {_failed, last} -> {:ok, scrub(last, secret), not settled?(last)}
    end
  end

  @doc "Fetches a task with `GetTask`."
  @spec get_task(target(), String.t(), keyword()) ::
          {:ok, map()} | {:error, :needs_auth | String.t()}
  def get_task(target, task_id, opts),
    do: target |> call("GetTask", %{"id" => task_id}, opts) |> checked_task()

  @doc "Cancels a task with `CancelTask`."
  @spec cancel_task(target(), String.t(), keyword()) ::
          {:ok, map()} | {:error, :needs_auth | String.t()}
  def cancel_task(target, task_id, opts),
    do: target |> call("CancelTask", %{"id" => task_id}, opts) |> checked_task()

  defp checked_task({:ok, task}), do: if(task?(task), do: {:ok, task}, else: invalid_task())
  defp checked_task(error), do: error

  # A task the renderer can read: a map whose status, when present, is a map
  # with a text state, and whose artifacts, when present, are maps.
  defp task?(%{} = task) do
    case Map.get(task, "status", %{}) do
      %{} = status ->
        is_binary(Map.get(status, "state", "")) and list_of?(task["artifacts"], &is_map/1)

      _other ->
        false
    end
  end

  defp task?(_task), do: false

  defp invalid_task, do: {:error, "agent returned an invalid task"}

  defp send_params(message, return_immediately),
    do: %{"message" => message, "configuration" => %{"returnImmediately" => return_immediately}}

  defp call(target, method, params, opts) do
    deadline = Keyword.fetch!(opts, :deadline_ms)
    body = rpc_body(method, params)
    authorized(target, deadline, &call_once(target.url, &1, &2, body, deadline))
  end

  defp call_once(url, headers, secret, body, deadline) do
    fetch = fn _progress -> fetch(:post, url, headers, "application/json", body, deadline) end

    case bounded(fetch, deadline) do
      {{:ok, 401, _body}, _last} ->
        :unauthorized

      {{:ok, status, body}, _last} ->
        case rpc_result(status, body) do
          {:ok, result} -> {:ok, scrub(result, secret)}
          {:error, reason} -> {:error, redact(reason, secret)}
        end

      {{:error, reason}, _last} ->
        {:error, redact(reason, secret)}

      {:timeout, _last} ->
        {:error, "timed out waiting for the agent"}
    end
  end

  # Runs `request.(headers, secret)` with the target's headers and, for an
  # OAuth agent, its bearer token; `secret` is every credential sent so far,
  # which the request scrubs from its output. An agent that answers 401 gets
  # one fresh token and one retry, then the call needs a sign-in. Without
  # OAuth a 401 is final.
  defp authorized(%{oauth_resource: nil} = target, _deadline, request) do
    case request.(target.headers, target.headers) do
      :unauthorized -> {:error, "agent rejected credentials (HTTP 401)"}
      result -> result
    end
  end

  defp authorized(target, deadline, request) do
    case bearer(target, [], deadline) do
      # Not signed in: the card may also accept the configured headers (its
      # requirements are alternatives), so try them; a 401 asks for a sign-in.
      {:ok, headers, nil} ->
        with :unauthorized <- request.(headers, headers), do: {:error, :needs_auth}

      {:ok, first, fingerprint} ->
        with :unauthorized <- request.(first, first),
             {:ok, headers, _fingerprint} <- bearer(target, [reject: fingerprint], deadline),
             :unauthorized <- request.(headers, headers ++ first) do
          {:error, :needs_auth}
        end

      error ->
        error
    end
  end

  # Getting a token may wait on another refresh's lease, so it shares the
  # call's deadline. It runs in a process the deadline does not kill: a
  # refresh that already rotated the token must still store it.
  defp bearer(target, opts, deadline) do
    case detached(fn -> Yach.MCP.OAuth.access_token(target.oauth_resource, opts) end, deadline) do
      {:ok, {:ok, token, fingerprint}} ->
        {:ok, target.headers ++ [{"authorization", "Bearer " <> token}], fingerprint}

      {:ok, :signed_out} ->
        {:ok, target.headers, nil}

      {:ok, {:error, message}} ->
        {:error, message}

      :timeout ->
        {:error, "timed out waiting for the sign-in token"}
    end
  end

  # Runs `fun` in an unlinked process and waits for it until `deadline`; the
  # process finishes its work even when the caller stops waiting. The reply
  # goes to an alias removed at the deadline, so a late token is dropped
  # instead of sitting in the caller's mailbox.
  defp detached(fun, deadline) do
    reply_to = Process.alias()

    spawn(fn ->
      result =
        try do
          fun.()
        rescue
          error -> {:error, "sign-in token failed: #{reason(error)}"}
        catch
          _kind, _value -> {:error, "sign-in token failed"}
        end

      send(reply_to, {reply_to, result})
    end)

    receive do
      {^reply_to, result} ->
        Process.unalias(reply_to)
        {:ok, result}
    after
      max(deadline - now(), 0) ->
        Process.unalias(reply_to)

        receive do
          {^reply_to, _result} -> :timeout
        after
          0 -> :timeout
        end
    end
  end

  # Quiver's `receive_timeout` bounds only parts of a request, so every call
  # runs `fun.(progress)` in a worker killed at the deadline. The worker is
  # linked so it dies with a caller that dies, and unlinks before it ends or
  # is killed, so a caller that traps exits never gets an exit signal.
  # `progress` reports a snapshot; the caller keeps only the latest, returned
  # with the result (or `:timeout`) as `{result, last}`.
  defp bounded(fun, deadline) do
    caller = self()
    ref = make_ref()
    progress = fn snapshot -> send(caller, {ref, :progress, snapshot}) end

    pid =
      spawn_link(fn ->
        result =
          try do
            fun.(progress)
          rescue
            error -> {:error, "request failed: #{reason(error)}"}
          catch
            _kind, _value -> {:error, "request failed"}
          end

        Process.unlink(caller)
        send(caller, {ref, :done, result})
      end)

    await(ref, pid, Process.monitor(pid), deadline, nil)
  end

  defp await(ref, pid, monitor, deadline, last) do
    timeout = deadline - now()

    if timeout <= 0 do
      stop(ref, pid, monitor, last)
    else
      receive do
        {^ref, :progress, snapshot} ->
          await(ref, pid, monitor, deadline, snapshot)

        {^ref, :done, result} ->
          Process.demonitor(monitor, [:flush])
          {result, last}

        {:DOWN, ^monitor, :process, ^pid, _reason} ->
          {{:error, "request failed"}, drain(ref, last)}
      after
        timeout -> stop(ref, pid, monitor, last)
      end
    end
  end

  defp stop(ref, pid, monitor, last) do
    Process.unlink(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
    end

    {:timeout, drain(ref, last)}
  end

  # After the worker is down its messages are all in the mailbox.
  defp drain(ref, last) do
    receive do
      {^ref, :progress, snapshot} -> drain(ref, snapshot)
      {^ref, :done, _result} -> drain(ref, last)
    after
      0 -> last
    end
  end

  # Streams the response so status and headers arrive without waiting for a
  # body (Quiver 0.4 `request/2` waits on an empty body until its own receive
  # timeout), then reads the body unless it is declared empty.
  defp fetch(method, url, headers, accept, body, deadline) do
    request = build(method, url, headers, accept)
    request = if body, do: Quiver.body(request, body), else: request

    case Quiver.stream_request(request, name: @pool, receive_timeout: remaining(deadline)) do
      {:ok, %Quiver.StreamResponse{status: status, headers: headers, body: stream}} ->
        if status == 401 or empty?(headers),
          do: {:ok, status, ""},
          else: status_body(status, stream)

      {:error, error} ->
        {:error, request_error(error, deadline)}
    end
  end

  defp status_body(status, stream) do
    with {:ok, body} <- read_body(stream), do: {:ok, status, body}
  end

  # A JSON answer to a streaming request.
  defp json_reply(status, stream) do
    with {:ok, body} <- read_body(stream), do: single_reply(body, status)
  end

  defp empty?(headers), do: Enum.any?(headers, &match?({"content-length", "0"}, &1))

  defp stream(url, headers, params, report, deadline) do
    request =
      build(:post, url, headers, "text/event-stream")
      |> Quiver.body(rpc_body("SendStreamingMessage", params))

    case Quiver.stream_request(request, name: @pool, receive_timeout: remaining(deadline)) do
      {:ok, %Quiver.StreamResponse{status: 401}} ->
        :unauthorized

      {:ok, %Quiver.StreamResponse{status: 200, headers: headers, body: body}} ->
        cond do
          event_stream?(headers) -> read_events(body, report)
          empty?(headers) -> {:error, "agent returned an empty response"}
          true -> json_reply(200, body)
        end

      {:ok, %Quiver.StreamResponse{status: status, headers: headers, body: body}} ->
        if empty?(headers),
          do: {:error, "agent returned HTTP #{status}"},
          else: json_reply(status, body)

      {:error, error} ->
        {:error, request_error(error, deadline)}
    end
  rescue
    error -> {:error, "stream failed: #{reason(error)}"}
  end

  # A non-streaming answer to a streaming request: one JSON-RPC response.
  defp single_reply(body, status) do
    case rpc_result(status, body) do
      {:ok, result} -> reply_state(result)
      {:error, message} -> {:rpc_error, message}
    end
  end

  # SSE chunks do not align with events (or with a `\r\n` pair), so the
  # unfinished tail of each chunk is carried into the next one.
  defp read_events(body, report) do
    body
    |> Enum.reduce_while({"", nil}, fn chunk, {buffer, last} ->
      {events, rest} = split_events(String.replace(buffer <> chunk, "\r\n", "\n"))

      if byte_size(rest) > @body_limit do
        {:halt, {:error, "agent sent an event over #{div(@body_limit, 1_000_000)} MB"}}
      else
        events
        |> Enum.reduce_while({:ok, last}, &event(&1, &2, report))
        |> next_chunk(rest)
      end
    end)
    |> case do
      {:error, _} = error -> error
      {:rpc_error, _} = error -> error
      {:ok, last} -> {:ok, last}
      {_rest, nil} -> {:error, "stream ended without a task or message"}
      {_rest, last} -> {:ok, last}
    end
  end

  defp next_chunk({:ok, last}, rest) do
    if settled?(last), do: {:halt, {:ok, last}}, else: {:cont, {rest, last}}
  end

  defp next_chunk({:rpc_error, _} = error, _rest), do: {:halt, error}

  defp read_body(stream) do
    Enum.reduce_while(stream, {:ok, ""}, fn chunk, {:ok, body} ->
      body = body <> chunk

      if byte_size(body) > @body_limit,
        do: {:halt, {:error, "agent response is over #{div(@body_limit, 1_000_000)} MB"}},
        else: {:cont, {:ok, body}}
    end)
  end

  defp split_events(text) do
    parts = String.split(text, "\n\n")
    {Enum.drop(parts, -1), List.last(parts)}
  end

  defp event(raw, {:ok, last}, report) do
    data =
      for "data:" <> rest <- String.split(raw, "\n"),
          into: "",
          do: String.trim_leading(rest)

    case JSON.decode(data) do
      {:ok, %{"error" => error}} when not is_nil(error) ->
        {:halt, {:rpc_error, rpc_error(error)}}

      {:ok, %{"result" => %{} = result}} ->
        case merge(last, result) do
          {:ok, state} ->
            report.(state, result)
            {:cont, {:ok, state}}

          :ignore ->
            {:cont, {:ok, last}}
        end

      _comment_or_keepalive ->
        {:cont, {:ok, last}}
    end
  end

  # Malformed events (a non-map task, status or artifact) are ignored and
  # never reach `on_event`.
  defp merge(_last, %{"task" => task}),
    do: if(task?(task), do: {:ok, {:task, task}}, else: :ignore)

  defp merge(_last, %{"message" => %{} = message}), do: {:ok, {:message, message}}

  defp merge(last, %{"statusUpdate" => %{"status" => %{} = status} = update}),
    do: {:ok, {:task, Map.put(task_of(last, update), "status", status)}}

  defp merge(last, %{"artifactUpdate" => %{"artifact" => %{} = artifact} = update}) do
    task = task_of(last, update)
    artifacts = task["artifacts"] || []
    append? = update["append"] == true

    artifacts =
      case Enum.find_index(artifacts, &(&1["artifactId"] == artifact["artifactId"])) do
        nil ->
          artifacts ++ [artifact]

        index when append? ->
          List.update_at(artifacts, index, fn old ->
            Map.put(old, "parts", append_parts(old["parts"] || [], artifact["parts"] || []))
          end)

        index ->
          List.replace_at(artifacts, index, artifact)
      end

    {:ok, {:task, Map.put(task, "artifacts", artifacts)}}
  end

  defp merge(_last, _unknown), do: :ignore

  # A streamed text arrives in chunks: a chunk that continues a text part is
  # joined to it, so the text reads whole instead of one chunk per part.
  defp append_parts(old, [%{"text" => more} | rest] = new) when is_binary(more) do
    case List.last(old) do
      %{"text" => text} = last when is_binary(text) ->
        Enum.drop(old, -1) ++ [%{last | "text" => text <> more} | rest]

      _other ->
        old ++ new
    end
  end

  defp append_parts(old, new), do: old ++ new

  defp task_of({:task, task}, _update), do: task
  defp task_of(_last, update), do: %{"id" => update["taskId"], "contextId" => update["contextId"]}

  defp settled?({:task, task}), do: Render.final?(task) or Render.interrupted?(task)
  defp settled?({:message, _message}), do: true
  defp settled?(nil), do: false

  defp rpc_body(method, params),
    do:
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => System.unique_integer([:positive]),
        "method" => method,
        "params" => params
      })

  defp rpc_result(status, body) do
    case JSON.decode(IO.iodata_to_binary(body || "")) do
      {:ok, %{"error" => error}} when not is_nil(error) -> {:error, rpc_error(error)}
      {:ok, %{"result" => result}} when status == 200 -> {:ok, result}
      _other when status == 200 -> {:error, "agent returned an invalid JSON-RPC response"}
      _other -> {:error, "agent returned HTTP #{status}"}
    end
  end

  defp rpc_error(%{"code" => code} = error) when is_integer(code),
    do: "#{Map.get(@errors, code, "error")} (#{code}): #{error["message"]}"

  defp rpc_error(_error), do: "agent returned an invalid JSON-RPC error"

  # The protocol headers are always ours; a configured one never doubles them.
  defp build(method, url, headers, accept) do
    custom = Enum.reject(headers, fn {key, _value} -> String.downcase(key) in @reserved end)

    Enum.reduce(
      [{"a2a-version", "1.0"}, {"content-type", "application/json"}, {"accept", accept} | custom],
      Quiver.new(method, url),
      fn {key, value}, request -> Quiver.header(request, key, value) end
    )
  end

  defp event_stream?(headers),
    do:
      Enum.any?(headers, fn {key, value} ->
        String.downcase(key) == "content-type" and String.starts_with?(value, "text/event-stream")
      end)

  defp card_url(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, path: path} = uri
      when scheme in ["http", "https"] and host not in [nil, ""] ->
        if is_binary(path) and String.ends_with?(path, ".json"),
          do: {:ok, url},
          else:
            {:ok,
             URI.to_string(%URI{
               uri
               | path: "/.well-known/agent-card.json",
                 query: nil,
                 fragment: nil
             })}

      _other ->
        {:error, "agent url must be an http or https URL"}
    end
  end

  defp interface(card) do
    Enum.find_value(
      List.wrap(card["supportedInterfaces"]),
      {:error, "agent supports no A2A 1.0 JSON-RPC interface"},
      fn
        %{"url" => url, "protocolBinding" => "JSONRPC", "protocolVersion" => version}
        when is_binary(url) and is_binary(version) ->
          if Regex.match?(~r/\A1\.\d+\z/, version), do: {:ok, url}

        _other ->
          nil
      end
    )
  end

  defp same_origin(_configured, _interface, true), do: :ok

  defp same_origin(configured, interface, false) do
    if origin(configured) == origin(interface),
      do: :ok,
      else:
        {:error,
         "agent interface is on another origin; set cross_origin: true to send credentials there"}
  end

  defp origin(url) do
    uri = URI.parse(url)
    {uri.scheme, uri.host && String.downcase(uri.host), uri.port}
  end

  defp headers(headers) do
    Enum.reduce_while(headers, {:ok, []}, fn {key, value}, {:ok, acc} ->
      key = String.downcase(key)

      with false <- key in @reserved,
           {:ok, value} <- Config.resolve(value) do
        {:cont, {:ok, [{key, value} | acc]}}
      else
        true -> {:halt, {:error, "header #{key} is set by Yach and cannot be configured"}}
        {:error, message} -> {:halt, {:error, "header #{key}: #{message}"}}
      end
    end)
  end

  # An agent may echo a header (an API key) in its error text. Values under 4
  # bytes are left alone: replacing them would mangle ordinary text.
  defp redact(text, headers), do: replace(text, secrets(headers, 4))

  # Results are scrubbed too, of credentials long enough not to be ordinary
  # words: an `x-org: acme` header must not hide every "acme".
  defp scrub(term, headers), do: scrub_term(term, secrets(headers, 12))

  defp scrub_term(text, secrets) when is_binary(text), do: replace(text, secrets)
  defp scrub_term(list, secrets) when is_list(list), do: Enum.map(list, &scrub_term(&1, secrets))

  defp scrub_term(%{} = map, secrets) when not is_struct(map),
    do:
      Map.new(map, fn {key, value} -> {scrub_term(key, secrets), scrub_term(value, secrets)} end)

  defp scrub_term({kind, value}, secrets) when kind in [:task, :message],
    do: {kind, scrub_term(value, secrets)}

  defp scrub_term(other, _secrets), do: other

  # Only what the card shows is scrubbed; interfaces and security schemes are
  # used for routing and sign-in and stay as published.
  @card_routing ~w(supportedInterfaces securitySchemes securityRequirements capabilities)
  defp scrub_card(card, headers) do
    secrets = secrets(headers, 12)

    Map.new(card, fn
      {key, value} when key in @card_routing -> {key, value}
      {key, value} -> {key, scrub_term(value, secrets)}
    end)
  end

  defp replace(text, secrets),
    do: Enum.reduce(secrets, text, &String.replace(&2, &1, "[redacted]"))

  # Header values sent and, for a scheme like `Bearer <token>`, the bare
  # credential: at least `min` bytes long, except the `authorization` header,
  # whose credential is always a secret.
  defp secrets(headers, min) do
    for {key, value} <- headers,
        secret <- Enum.uniq([value, value |> String.split(" ", parts: 2) |> List.last()]),
        byte_size(secret) >= if(String.downcase(key) == "authorization", do: 1, else: min),
        do: secret
  end

  defp request_error(error, deadline) do
    if now() >= deadline,
      do: "timed out waiting for the agent",
      else: "request failed: #{reason(error)}"
  end

  defp reason(error) when is_exception(error), do: Exception.message(error)
  defp reason(_error), do: "unexpected error"

  defp remaining(deadline), do: max(deadline - now(), 1)
  defp now, do: System.monotonic_time(:millisecond)
end
