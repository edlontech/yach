defmodule Yach.Tools.Skill do
  @moduledoc """
  Loads an enabled skill by name and returns its `SKILL.md` body, wrapped in
  the same `<skill>` block an armed skill uses, so the model gets the
  instructions without knowing where the skill lives. Blacklisted and unknown
  skills are refused. The session server broadcasts `:skill_loaded` for a
  successful call.
  """
  @behaviour Yach.Tool

  @impl true
  def spec do
    %Sycophant.Tool{
      name: "skill",
      description:
        "Load a skill from <available_skills> by name and return its instructions. " <>
          "Call it before doing work that matches a skill's description, then follow it. " <>
          "Relative paths in the skill resolve against the folder shown in the result.",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "name" => %{"type" => "string", "description" => "The skill name"}
        },
        "required" => ["name"]
      },
      function: nil,
      strict: false
    }
  end

  @impl true
  def call(%{"name" => name}, context) when is_binary(name) do
    with {:ok, skill} <- find(context.cwd, name),
         {:ok, skill} <- Yach.Skills.load(skill) do
      {:ok,
       "<skill name=\"#{skill.name}\" path=\"#{skill.path}\">\n" <>
         String.trim_trailing(skill.body) <>
         "\n</skill>\nRelative paths in this skill resolve against #{skill.dir}"}
    end
  end

  def call(_arguments, _context), do: {:error, "missing name"}

  @doc "The enabled skill named `name` visible from `cwd`."
  @spec find(Path.t(), String.t()) :: {:ok, Yach.Skill.t()} | {:error, String.t()}
  def find(cwd, name) do
    case Enum.find(Yach.Skills.enabled(cwd), &(&1.name == name)) do
      nil -> {:error, "unknown or disabled skill: #{name}"}
      skill -> {:ok, skill}
    end
  end
end
