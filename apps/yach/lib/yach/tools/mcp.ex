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

  @actions ["search", "describe", "call", "servers"]

  @impl true
  def spec do
    %Sycophant.Tool{
      name: "mcp",
      description:
        "Use tools from MCP servers. Pass exactly one action per call. " <>
          "search: words or /regex/, lists matching tools as name: summary. " <>
          "describe: a tool name, returns its description and input schema. " <>
          "call: a tool name, runs it with args (an object). " <>
          "servers: true, lists the configured servers and their status. " <>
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
      [action] -> run(action, arguments[action], Yach.Plugins.scope_keys(context.cwd))
      _other -> {:error, "exactly one of search, describe, call or servers is required"}
    end
  end

  defp run("search", query, keys) when is_binary(query) do
    case Yach.MCP.Catalog.search(keys, query) do
      [] -> {:ok, "no tools match"}
      results -> {:ok, Enum.map_join(results, "\n", &"#{&1.name}: #{&1.summary}")}
    end
  end

  defp run("describe", name, keys) when is_binary(name) do
    case Yach.MCP.Catalog.describe(keys, name) do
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
    case Yach.MCP.Catalog.servers(keys) do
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

  defp status(%{status: :needs_auth, id: id}), do: "needs sign-in (run /mcp login #{id})"
  defp status(%{status: status}), do: status
end
