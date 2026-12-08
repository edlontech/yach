defmodule Yach.PortableHooks.HTTP do
  @moduledoc """
  Runs an `http` hook handler: POSTs the payload as JSON to `"url"`.

  Redirects are not followed. Header values may reference `$VAR` or
  `${VAR}`; only names in `"allowedEnvVars"` are read from the environment,
  any other reference becomes an empty string. The response body is read up
  to 1 MiB within the handler's deadline.
  Anything larger is an error.

  A 2xx with an empty body is `{:text, ""}` and one with a JSON object is
  `{:ok, map}`. Any other body, a non-2xx status or a connection failure is
  an error.
  """

  alias Yach.PortableHooks.Handler

  @body_max 1_048_576
  @env_ref ~r/\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)/

  @doc "Sends `payload` to the handler's URL."
  @spec run(map(), map(), map()) :: Handler.result()
  def run(%{"url" => url} = handler, payload, %{deadline_ms: deadline}) when is_binary(url) do
    with :ok <- check_url(url),
         {:ok, headers} <- headers(handler) do
      request =
        Enum.reduce(
          [{"content-type", "application/json"} | headers],
          Quiver.new(:post, url),
          fn {key, value}, request -> Quiver.header(request, key, value) end
        )
        |> Quiver.body(JSON.encode!(payload))

      timeout = max(deadline - System.monotonic_time(:millisecond), 1)

      case Quiver.stream_request(request, name: Yach.MCP.Quiver, receive_timeout: timeout) do
        {:ok, %Quiver.StreamResponse{status: status}} when status not in 200..299 ->
          # Quiver releases the stream when this handler task exits.
          {:error, {:http_status, status}}

        {:ok, %Quiver.StreamResponse{status: status, headers: headers, body: body}} ->
          response(status, headers, body)

        {:error, error} ->
          {:error, {:request_failed, error}}
      end
    end
  end

  def run(_handler, _payload, _context), do: {:error, {:invalid_handler, "url must be a string"}}

  defp check_url(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and host not in [nil, ""] ->
        :ok

      _ ->
        {:error, {:invalid_handler, "url must be an http or https URL"}}
    end
  end

  defp headers(handler) do
    allowed = Map.get(handler, "allowedEnvVars", [])

    with headers when is_map(headers) <- Map.get(handler, "headers", %{}),
         true <- is_list(allowed) and Enum.all?(allowed, &is_binary/1),
         true <- Enum.all?(headers, fn {k, v} -> is_binary(k) and is_binary(v) end) do
      headers
      |> Enum.map(fn {key, value} -> {String.downcase(key), interpolate(value, allowed)} end)
      |> reject_line_breaks()
    else
      _ ->
        {:error,
         {:invalid_handler, "headers must map strings to strings and allowedEnvVars list names"}}
    end
  end

  defp reject_line_breaks(headers) do
    Enum.reduce_while(headers, {:ok, []}, fn {key, value}, {:ok, acc} ->
      if String.contains?(key <> value, ["\r", "\n"]),
        do: {:halt, {:error, {:invalid_handler, "header #{key} contains a line break"}}},
        else: {:cont, {:ok, acc ++ [{key, value}]}}
    end)
  end

  defp interpolate(value, allowed) do
    Regex.replace(@env_ref, value, fn _match, braced, bare ->
      name = if braced == "", do: bare, else: braced
      if name in allowed, do: System.get_env(name, ""), else: ""
    end)
  end

  defp response(status, headers, body) do
    if status in [204, 205] or {"content-length", "0"} in headers do
      {:text, ""}
    else
      with {:ok, text} <- read(body), do: decode(text)
    end
  end

  defp read(body) do
    body
    |> Enum.reduce_while({[], 0}, fn chunk, {acc, size} ->
      size = size + byte_size(chunk)
      if size > @body_max, do: {:halt, :too_large}, else: {:cont, {[acc | chunk], size}}
    end)
    |> case do
      :too_large -> {:error, {:body_too_large, @body_max}}
      {acc, _size} -> {:ok, IO.iodata_to_binary(acc)}
    end
  end

  defp decode(text) do
    if String.trim(text) == "" do
      {:text, ""}
    else
      case Handler.output(text) do
        {:ok, object} -> {:ok, object}
        {:text, _} -> {:error, {:invalid_body, "response body is not a JSON object"}}
        {:error, _} = error -> error
      end
    end
  end
end
