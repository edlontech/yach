defmodule Yach.Commands.A2A do
  @moduledoc """
  `/a2a`: shows each A2A agent visible to the session as
  `id (scope): <card name>, N skills` or `id (scope): <error>`, then one
  indented line per config warning. Cards not yet cached are fetched first,
  for at most 10 seconds.

    * `/a2a reload` re-reads the global and project A2A config and lists its
      warnings.
  """
  @behaviour Yach.Command

  alias Yach.A2A.Directory

  @usage "usage: /a2a [reload]"
  @card_budget 10_000

  @impl true
  def name, do: "a2a"

  @impl true
  def description, do: "list A2A agents or reload their config"

  @impl true
  def call(args, context) do
    case String.split(args) do
      [] -> list(context)
      ["reload"] -> reload(context)
      _other -> {:error, @usage}
    end
  end

  defp list(context) do
    keys = Yach.ProjectTrust.scope_keys(context.cwd)
    deadline = System.monotonic_time(:millisecond) + @card_budget

    lines =
      case Directory.load_cards(keys, deadline) do
        [] -> ["no A2A agents declared"]
        agents -> Enum.map(agents, &Directory.line/1)
      end

    Yach.UI.notify(context, Enum.join(lines ++ warnings(keys), "\n"))
  end

  defp reload(context) do
    case Directory.reload(context.cwd) do
      :ok ->
        keys = Yach.ProjectTrust.scope_keys(context.cwd)
        Yach.UI.notify(context, Enum.join(["reload: ok" | warnings(keys)], "\n"))

      {:error, reason} ->
        Yach.UI.notify(context, "reload: #{inspect(reason)}")
    end
  end

  defp warnings(keys), do: Enum.map(Directory.config_warnings(keys), &"  warning: #{&1}")
end
