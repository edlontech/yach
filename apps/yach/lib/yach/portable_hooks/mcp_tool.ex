defmodule Yach.PortableHooks.MCPTool do
  @moduledoc """
  Runs an `mcp_tool` hook handler: calls `"tool"` on the configured MCP
  server `"server"` as `<server>__<tool>` from the session's scopes.

  String values in `"input"` may hold `${path}` references into the hook
  input, such as `"${tool_input.file_path}"`. A string that is only one
  reference takes the referenced value as is; embedded references become
  text, and a missing path becomes an empty string. The call first passes
  the session's plugin hooks and permission checks, without portable hooks,
  then its text is read like command stdout. An `isError` result is an error.
  """

  alias Yach.MCP.Catalog
  alias Yach.PortableHooks.Handler
  alias Yach.Tool.Entry

  @reference ~r/\$\{([^}]+)\}/

  @doc "Calls the handler's MCP tool with input built from `payload`."
  @spec run(map(), map(), map()) :: Handler.result()
  def run(%{"server" => server, "tool" => tool} = handler, payload, context)
      when is_binary(server) and is_binary(tool) do
    name = server <> "__" <> tool

    with {:ok, input} <- input(handler, payload),
         {:ok, snapshot} <- Yach.Plugins.snapshot(context.cwd),
         {:ok, entry} <- entry(snapshot, name) do
      call(snapshot, entry, name, input, context)
    end
  end

  def run(_handler, _payload, _context),
    do: {:error, {:invalid_handler, "server and tool must be strings"}}

  defp call(snapshot, entry, name, input, context) do
    id = "hook:mcp:" <> Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    context = context |> Map.delete(:portable_hooks) |> Map.put(:tool_call_id, id)
    call = %{id: id, name: name, arguments: input}

    with {:ok, arguments, _hook_id} <- Yach.Hooks.before_tool(snapshot, entry, call, context) do
      case Entry.call(entry, arguments, context) do
        {:ok, text} -> Handler.output(text)
        {:ok, text, _images} -> Handler.output(text)
        {:error, _} = error -> error
      end
    end
  end

  defp input(handler, payload) do
    case Map.get(handler, "input", %{}) do
      input when is_map(input) -> {:ok, substitute(input, payload)}
      _ -> {:error, {:invalid_handler, "input must be an object"}}
    end
  end

  defp entry(snapshot, name) do
    case Catalog.entry(snapshot.scope_keys, name) do
      {:ok, entry} -> {:ok, entry}
      :error -> {:error, {:unknown_tool, name}}
    end
  end

  defp substitute(map, payload) when is_map(map),
    do: Map.new(map, fn {key, value} -> {key, substitute(value, payload)} end)

  defp substitute(list, payload) when is_list(list), do: Enum.map(list, &substitute(&1, payload))

  defp substitute(text, payload) when is_binary(text) do
    case Regex.run(@reference, text) do
      [^text, path] ->
        lookup(payload, path) || ""

      _ ->
        Regex.replace(@reference, text, fn _match, path -> embed(lookup(payload, path)) end)
    end
  end

  defp substitute(value, _payload), do: value

  defp embed(nil), do: ""
  defp embed(value) when is_binary(value), do: value
  defp embed(value), do: JSON.encode!(value)

  defp lookup(payload, path) do
    path
    |> String.split(".")
    |> Enum.reduce_while(payload, fn key, value ->
      case value do
        %{^key => next} -> {:cont, next}
        _ -> {:halt, nil}
      end
    end)
  end
end
