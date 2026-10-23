defmodule Yach.Commands.MCP do
  @moduledoc """
  `/mcp`: shows each MCP server visible to the session as
  `id (scope): status, N tools[, reason]`, with one indented line per warning.
  `/mcp reconnect ID` stops that server, drops its cached catalog and probes
  it again.
  """
  @behaviour Yach.Command

  @impl true
  def name, do: "mcp"

  @impl true
  def description, do: "list MCP servers or reconnect one"

  @impl true
  def call(args, context) do
    case String.trim(args) do
      "" ->
        list(context)

      "reconnect " <> id ->
        id = String.trim(id)

        case Yach.MCP.Catalog.reconnect(context.cwd, id) do
          :ok ->
            Yach.UI.notify(context, "reconnect #{id}: ok")

          {:error, reason} when is_binary(reason) ->
            Yach.UI.notify(context, "reconnect #{id}: #{reason}")

          {:error, reason} ->
            Yach.UI.notify(context, "reconnect #{id}: #{inspect(reason)}")
        end

      _ ->
        {:error, "usage: /mcp [reconnect <id>]"}
    end
  end

  defp list(context) do
    case Yach.MCP.Catalog.servers(Yach.Plugins.scope_keys(context.cwd)) do
      [] -> Yach.UI.notify(context, "no MCP servers declared")
      servers -> Yach.UI.notify(context, Enum.map_join(servers, "\n", &line/1))
    end
  end

  defp line(server) do
    status = if server.enabled, do: server.status, else: :disabled
    head = "#{server.id} (#{server.scope}): #{status}, #{server.tool_count} tools"

    head =
      if server.disabled_count > 0, do: "#{head} (#{server.disabled_count} disabled)", else: head

    head = if server.reason, do: "#{head}, #{server.reason}", else: head
    Enum.join([head | Enum.map(server.warnings, &"  warning: #{&1}")], "\n")
  end
end
