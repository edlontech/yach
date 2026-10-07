defmodule Yach.Skill do
  @moduledoc """
  A skill discovered on disk: a folder holding a `SKILL.md` whose frontmatter
  names and describes it. `body` is `nil` until `Yach.Skills.load/1` fills it
  with the markdown after the frontmatter.
  """

  defstruct [:name, :description, :path, :dir, :scope, body: nil]

  @type scope :: :project_yach | :project_agents | :home_yach | :home_agents
  @type t :: %__MODULE__{
          name: String.t(),
          description: String.t(),
          path: Path.t(),
          dir: Path.t(),
          scope: scope(),
          body: String.t() | nil
        }
end
