defmodule Yach.Commands.Tools do
  @moduledoc "`/tools`: shows the tools visible to the session, one `name: description` line each."
  @behaviour Yach.Command

  @impl true
  def name, do: "tools"

  @impl true
  def description, do: "list the registered tools"

  @impl true
  def call(_args, context) do
    text =
      context.cwd
      |> Yach.Plugins.scope_keys()
      |> Yach.Tool.Registry.list_visible()
      |> Enum.map(& &1.spec)
      |> Enum.sort_by(& &1.name)
      |> Enum.map_join("\n", &"#{&1.name}: #{&1.description}")

    Yach.UI.notify(context, text)
  end
end
