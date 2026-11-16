defmodule Yach.Tools.MCP do
  @moduledoc """
  The `mcp` proxy tool: one entry that searches, describes and lists the tools
  of every declared MCP server, so ten servers cost the model no more context
  than one built-in.

  `Yach.MCP.Catalog` registers it per scope with at least one server; it is
  never a startup built-in. A `call` action never reaches `call/2`: the
  session resolves it to the inner tool before hooks run.
  """
  @behaviour Yach.Tool
  alias Yach.MCP.Catalog

  @actions ["search", "describe", "call", "servers"]

  @impl true
  def spec do
    %Sycophant.Tool{
      name: "mcp",
      description:
        "Use tools from MCP servers. Servers start automatically on the first call, " <>
          "so an idle server is available: call its tools without checking status first. " <>
          "Pass exactly one action per call. " <>
          "search: words or /regex/, lists matching tools as name: summary. " <>
          "describe: a tool name, returns its description and input schema. " <>
          "call: a tool name, runs it with args (an object). " <>
          "servers: true, lists the configured servers and their status " <>
          "(idle, starting, running, failed, needs sign-in or disabled). " <>
          "Only disabled servers and servers that need sign-in cannot be called; " <>
          "a failed server is retried on the next call. " <>
          "Tool names look like server__tool.",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "search" => %{"type" => "string"},
          "describe" => %{"type" => "string"},
          "call" => %{"type" => "string"},
          "args" => %{"type" => "object"},
          "servers" => %{"type" => "boolean"}
        }
      },
      function: nil,
      strict: false
    }
  end

  @impl true
  def call(arguments, context) do
    case Enum.filter(@actions, &Map.has_key?(arguments, &1)) do
      [action] -> run(action, arguments[action], Yach.ProjectTrust.scope_keys(context.cwd))
      _other -> {:error, "exactly one of search, describe, call or servers is required"}
    end
  end

  defp run("search", query, keys) when is_binary(query) do
    lines =
      case Catalog.search(keys, query) do
        [] -> ["no tools match"]
        results -> Enum.map(results, &"#{&1.name}: #{&1.summary}")
      end

    {:ok, Enum.join(lines ++ unlisted_note(keys), "\n")}
  end

  defp run("describe", name, keys) when is_binary(name) do
    case Catalog.describe(keys, name) do
      {:ok, %{spec: spec, annotations: annotations}} ->
        {:ok,
         Enum.join(
           [
             spec.name,
             spec.description,
             "annotations: " <> JSON.encode!(annotations),
             "parameters: " <> JSON.encode!(spec.parameters)
           ],
           "\n"
         )}

      :error ->
        {:error, "unknown tool #{name}"}
    end
  end

  defp run("servers", _value, keys) do
    case Catalog.servers(keys) do
      [] ->
        {:ok, "no MCP servers declared"}

      rows ->
        {:ok,
         Enum.map_join(
           rows,
           "\n",
           &"#{&1.id} (#{&1.scope}): #{status(&1)}, #{&1.tool_count} tools"
         )}
    end
  end

  defp run("call", _name, _keys), do: {:error, "unresolved proxy call"}

  defp run(action, _value, _keys), do: {:error, "#{action} must be a string"}

  defp unlisted_note(keys) do
    ids =
      for %{enabled: true, listed: false, status: status, id: id} <- Catalog.servers(keys),
          status != :needs_auth,
          do: id

    if ids == [],
      do: [],
      else: [
        "not searchable until started: #{Enum.join(ids, ", ")}. " <>
          "Any call to <server>__<tool> starts the server and lists its tools."
      ]
  end

  defp status(%{enabled: false}), do: "disabled"
  defp status(%{status: :needs_auth, id: id}), do: "needs sign-in (run /mcp login #{id})"
  defp status(%{status: :stopped}), do: "idle"
  defp status(%{status: :ready}), do: "running"
  defp status(%{status: status}), do: status
end
