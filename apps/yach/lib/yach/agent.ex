defmodule Yach.Agent do
  @moduledoc "An agent definition discovered from Markdown frontmatter, with its system prompt body."

  defstruct [
    :name,
    :description,
    :body,
    :path,
    :scope,
    :plugin,
    :display_name,
    :color,
    :model,
    :effort,
    :mode,
    :max_turns,
    :idle_timeout,
    :budget_warning,
    tools: ["*"],
    allowed_subagents: [],
    isolation: :none
  ]

  @type scope :: :project_yach | :project_agents | :home_yach | :home_agents | :plugin | :builtin
  @type t :: %__MODULE__{
          name: String.t(),
          description: String.t(),
          body: String.t(),
          path: Path.t(),
          scope: scope(),
          plugin: String.t() | nil,
          display_name: String.t() | nil,
          color: String.t() | nil,
          model: String.t() | nil,
          effort: Yach.Session.reasoning_effort() | nil,
          mode: :ask | :auto | :yolo | nil,
          max_turns: pos_integer() | nil,
          idle_timeout: pos_integer() | nil,
          budget_warning: float() | nil,
          tools: [String.t()],
          allowed_subagents: [String.t()],
          isolation: :none | :workspace
        }
end
