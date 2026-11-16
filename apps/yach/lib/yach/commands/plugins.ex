defmodule Yach.Commands.Plugins do
  @moduledoc """
  `/plugins`: shows each plugin visible to the session as
  `id (scope): status[: reason]`. `/plugins restart ID` restarts one plugin
  node and `/plugins reload` re-reads configuration and installation rows,
  then builds the plugins that are not installed yet in the background.
  """
  @behaviour Yach.Command

  @impl true
  def name, do: "plugins"

  @impl true
  def description, do: "list plugins, restart one, or reload configuration"

  @impl true
  def call(args, context) do
    case String.trim(args) do
      "" ->
        list(context)

      "reload" ->
        result = Yach.Plugins.reload(context.cwd)
        Yach.Plugins.install_missing(context.cwd)
        report(context, "reload", result)

      "restart " <> id ->
        id = String.trim(id)
        report(context, "restart #{id}", Yach.Plugins.restart(context.cwd, id))

      _ ->
        {:error, "usage: /plugins [restart <id> | reload]"}
    end
  end

  defp list(context) do
    case Yach.Plugins.list(context.cwd) do
      [] -> Yach.UI.notify(context, "no plugins declared")
      plugins -> Yach.UI.notify(context, Enum.map_join(plugins, "\n", &line/1))
    end
  end

  defp line(%{reason: nil} = plugin), do: "#{plugin.id} (#{plugin.scope}): #{plugin.status}"
  defp line(plugin), do: "#{plugin.id} (#{plugin.scope}): #{plugin.status}: #{plugin.reason}"

  defp report(context, action, :ok), do: Yach.UI.notify(context, action <> ": ok")

  defp report(context, action, {:error, reason}),
    do: Yach.UI.notify(context, "#{action} failed: #{inspect(reason)}")
end
