defmodule Yach.Commands.Skill do
  @moduledoc """
  `/skill`: lists the skills visible from the session directory, one
  `name: description` line each. `/skill NAME` loads that skill and arms it
  for the next prompt that starts a turn.
  """
  @behaviour Yach.Command

  alias Yach.Skills

  @impl true
  def name, do: "skill"

  @impl true
  def description, do: "list skills, or arm one for the next prompt"

  @impl true
  def call(args, context) do
    case String.trim(args) do
      "" -> list(context)
      name -> arm(name, context)
    end
  end

  defp list(context) do
    case Skills.list(context.cwd) do
      [] ->
        Yach.UI.notify(context, "no skills found")

      skills ->
        text =
          skills
          |> Enum.sort_by(& &1.name)
          |> Enum.map_join("\n", &"#{&1.name}: #{&1.description}")

        Yach.UI.notify(context, text)
    end
  end

  defp arm(name, context) do
    with {:ok, skill} <- fetch(name, context),
         {:ok, skill} <- Skills.load(skill),
         :ok <- Yach.Session.use_skill(context.session_id, skill) do
      Yach.UI.notify(context, "armed skill #{name} for the next prompt")
    end
  end

  defp fetch(name, context) do
    case Skills.fetch(context.cwd, name) do
      {:ok, skill} -> {:ok, skill}
      :error -> {:error, "unknown skill: #{name}"}
    end
  end
end
