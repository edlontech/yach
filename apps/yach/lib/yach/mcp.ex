defmodule Yach.MCP do
  @moduledoc """
  The dispatch target of every MCP tool entry, proxy or direct.

  `call_tool/5` runs in the session's tool task. It records itself as in
  flight first, so neither the idle timer nor a finishing probe can stop the
  server under it, then asks the owner for a ready client, calls the tool and
  renders the result as text. Every timeout is capped by `context.deadline_ms`, so no MCP
  request outlives the session's tool budget.

  A call refused for authorization is reported with `Yach.MCP.Server.auth_failed/3`;
  when the owner answers `:retry` (a 401 after sending a token) the call runs
  once more on a restarted client with a refreshed token. A refused request
  never ran the tool, so the retry cannot run it twice.
  """

  alias Yach.Error.Tool.Failed
  alias Yach.Error.Tool.Timeout
  alias Yach.MCP.Catalog
  alias Yach.MCP.Server

  @doc """
  Calls `tool` on `server_id` in `scope_key`. Text blocks are joined by
  newlines; images and resources become short placeholders; an `isError`
  result is a `Yach.Error.Tool.Failed` carrying the server's text.
  """
  @spec call_tool(String.t(), String.t(), String.t(), map(), Yach.Tool.context()) ::
          {:ok, String.t()} | {:error, Exception.t()}
  def call_tool(scope_key, server_id, tool, arguments, context) do
    metadata = %{scope_key: scope_key, server_id: server_id, tool: tool}

    :telemetry.span([:yach, :mcp, :call], metadata, fn ->
      result = run(scope_key, server_id, tool, arguments, context)
      {result, Map.put(metadata, :outcome, elem(result, 0))}
    end)
  end

  defp run(scope_key, server_id, tool, arguments, context) do
    name = "#{server_id}__#{tool}"
    server = Server.name(scope_key, server_id)

    with {:ok, decl} <- declaration(scope_key, server_id, name),
         :ok <- Server.checkout(server, context) do
      deadline = Map.get(context, :deadline_ms) || now() + decl.call_timeout

      try do
        with {:ok, client} <- Server.ensure_ready(server, budget(decl.start_timeout, deadline)) do
          invoke(server, client, {tool, arguments, name}, decl, deadline, false)
        end
      catch
        :exit, _reason -> {:error, %Failed{name: name, reason: "server exited during the call"}}
      after
        checkin(server)
      end
    end
  catch
    :exit, _reason ->
      {:error, %Failed{name: "#{server_id}__#{tool}", reason: "server unavailable"}}
  end

  defp invoke(server, client, {tool, arguments, name} = call, decl, deadline, retried?) do
    timeout = budget(decl.call_timeout, deadline)

    case Anubis.Client.call_tool(client, tool, arguments, timeout: timeout) do
      {:error, %Anubis.MCP.Error{data: %{original_reason: {:authorization_required, challenge}}}} ->
        reauthorize(server, client, challenge, call, decl, deadline, retried?)

      result ->
        render(result, name, timeout)
    end
  end

  defp reauthorize(_server, _client, _challenge, {_tool, _args, name}, decl, _deadline, true),
    do: {:error, %Failed{name: name, reason: "sign-in required, run /mcp login #{decl.id}"}}

  defp reauthorize(server, client, challenge, {_tool, _args, name} = call, decl, deadline, false) do
    case Server.auth_failed(server, client, challenge) do
      :retry ->
        with {:ok, client} <- Server.ensure_ready(server, budget(decl.start_timeout, deadline)),
             do: invoke(server, client, call, decl, deadline, true)

      {:needs_auth, message} ->
        {:error, %Failed{name: name, reason: message}}
    end
  end

  defp declaration(scope_key, server_id, name) do
    case Catalog.declaration(scope_key, server_id) do
      {:ok, decl} -> {:ok, decl}
      :error -> {:error, %Failed{name: name, reason: "unknown server"}}
    end
  end

  defp checkin(server) do
    Server.checkin(server)
  catch
    :exit, _reason -> :ok
  end

  defp now, do: System.monotonic_time(:millisecond)
  defp budget(limit, deadline), do: max(min(limit, deadline - now()), 1)

  defp render({:ok, %{is_error: true, result: result}}, name, _timeout),
    do: {:error, %Failed{name: name, reason: text(result)}}

  defp render({:ok, %{result: result}}, _name, _timeout), do: {:ok, text(result)}

  defp render({:error, %Anubis.MCP.Error{reason: reason}}, name, timeout)
       when reason in [:request_timeout, :timeout],
       do: {:error, %Timeout{name: name, timeout: timeout}}

  defp render({:error, %Anubis.MCP.Error{} = error}, name, _timeout),
    do: {:error, %Failed{name: name, reason: error.message || inspect(error.reason)}}

  defp render({:error, other}, name, _timeout),
    do: {:error, %Failed{name: name, reason: inspect(other)}}

  defp text(%{"content" => [_ | _] = content}), do: Enum.map_join(content, "\n", &block/1)

  defp text(%{"structuredContent" => structured}) when structured != nil,
    do: JSON.encode!(structured)

  defp text(_result), do: ""

  defp block(%{"type" => "text", "text" => text}), do: text

  defp block(%{"type" => "image", "mimeType" => mime, "data" => data}) do
    bytes =
      case Base.decode64(data) do
        {:ok, raw} -> byte_size(raw)
        :error -> 0
      end

    "[image #{mime}, #{div(bytes, 1024)} kB]"
  end

  defp block(%{"type" => "resource", "resource" => %{"uri" => uri}}), do: "[resource #{uri}]"
  defp block(%{"type" => type}), do: "[#{type}]"
  defp block(_block), do: "[unknown content]"
end
