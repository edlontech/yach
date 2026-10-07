defmodule Yach.Prompt do
  @moduledoc """
  Builds the text sent to the model: the system prompt with its skills
  listing, and user messages that carry armed skills. Pure functions, no IO.
  """

  alias Yach.Skill

  @skills_intro """
  # Skills

  Skills are folders of instructions for specific tasks. When a task matches a \
  skill's description, read its SKILL.md with the read tool before doing the \
  work and follow it. Relative paths inside a skill resolve against the skill's \
  folder.
  """

  @doc """
  The system prompt: `base` when given, otherwise a short default naming
  `cwd`, followed by an `<available_skills>` listing when `skills` is not empty.
  """
  @spec system(String.t() | nil, Path.t(), [Skill.t()]) :: String.t()
  def system(base, cwd, skills) do
    base = if is_binary(base) and base != "", do: base, else: default(cwd)

    case skills do
      [] -> base
      skills -> base <> "\n\n" <> @skills_intro <> "\n" <> listing(skills)
    end
  end

  @doc """
  The user message for `text`. Armed `skills` (with bodies) are prepended as
  `<skill>` blocks and recorded in the metadata as `"skills"` and `"prompt"`.
  """
  @spec user(String.t(), [Skill.t()]) :: Sycophant.Message.t()
  def user(text, []), do: Sycophant.Message.user(text)

  def user(text, skills) do
    blocks =
      Enum.map_join(skills, fn skill ->
        "<skill name=\"#{skill.name}\" path=\"#{skill.path}\">\n#{String.trim_trailing(skill.body)}\n</skill>\n"
      end)

    message = Sycophant.Message.user(blocks <> "\n" <> text)
    %{message | metadata: %{"skills" => Enum.map(skills, & &1.name), "prompt" => text}}
  end

  defp default(cwd) do
    "You are Yach, a coding assistant working in #{cwd}. " <>
      "Use the available tools to read and change files."
  end

  defp listing(skills) do
    entries =
      Enum.map_join(skills, "\n", fn skill ->
        """
          <skill>
            <name>#{escape(skill.name)}</name>
            <description>#{escape(skill.description)}</description>
            <location>#{skill.path}</location>
          </skill>\
        """
      end)

    "<available_skills>\n#{entries}\n</available_skills>"
  end

  defp escape(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end
end
