defmodule Yach.Commands.Agent do
  @moduledoc "`/agent <name> <task>`: spawns an agent from the current session."
  @behaviour Yach.Command
  alias Yach.Tools.Agents

  @impl true
  def name, do: "agent"

  @impl true
  def description, do: "spawn an agent for a task"

  @impl true
  def call(args, context) do
    case String.split(String.trim(args), ~r/\s+/, parts: 2) do
      [name, task] ->
        with {:ok, handle} <-
               Agents.spawn_agent(%{"agent" => name, "task" => task}, context),
             do: Yach.UI.notify(context, "spawned #{handle}")

      _missing ->
        {:error, "usage: /agent <name> <task>"}
    end
  end
end
