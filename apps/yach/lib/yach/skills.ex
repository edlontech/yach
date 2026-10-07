defmodule Yach.Skills do
  @moduledoc """
  Discovers Agent Skills on disk and loads their bodies.

  A skill is a folder with a `SKILL.md` whose YAML frontmatter has non-empty
  `name` and `description` strings; every other key is ignored. Folders are
  scanned from `dirs/2` in precedence order and the first skill with a given
  name wins. Nothing is cached: every call reads the disk.
  """

  require Logger

  alias Yach.Skill

  @doc "Skill directories for `cwd` and `home`, most specific first."
  @spec dirs(Path.t(), Path.t()) :: [{Skill.scope(), Path.t()}]
  def dirs(cwd, home) do
    cwd = Path.expand(cwd)
    home = Path.expand(home)

    [
      {:project_yach, Path.join(cwd, ".yach/skills")},
      {:project_agents, Path.join(cwd, ".agents/skills")},
      {:home_yach, Path.join(home, ".yach/skills")},
      {:home_agents, Path.join(home, ".agents/skills")}
    ]
  end

  @doc "Lists the skills visible from `cwd`; `home:` defaults to the user's home."
  @spec list(Path.t(), keyword()) :: [Skill.t()]
  def list(cwd, opts \\ []) do
    home = Keyword.get(opts, :home, System.user_home!())

    for(
      {scope, dir} <- dirs(cwd, home),
      skill_dir <- dir |> Path.join("*") |> Path.wildcard() |> Enum.sort(),
      path = Path.join(skill_dir, "SKILL.md"),
      File.regular?(path),
      {:ok, skill} <- [read_skill(path, skill_dir, scope)],
      do: skill
    )
    |> Enum.uniq_by(& &1.name)
  end

  @doc "Finds the skill named `name` visible from `cwd`; same options as `list/2`."
  @spec fetch(Path.t(), String.t(), keyword()) :: {:ok, Skill.t()} | :error
  def fetch(cwd, name, opts \\ []) do
    case Enum.find(list(cwd, opts), &(&1.name == name)) do
      nil -> :error
      skill -> {:ok, skill}
    end
  end

  @doc "Reads the skill's `SKILL.md` and fills `body` with the markdown after the frontmatter."
  @spec load(Skill.t()) :: {:ok, Skill.t()} | {:error, String.t()}
  def load(%Skill{path: path} = skill) do
    with {:ok, content} <- read(path),
         {:ok, _frontmatter, body} <- parse(content) do
      {:ok, %{skill | body: body}}
    else
      {:error, reason} -> {:error, "#{reason} in #{path}"}
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, content} -> {:ok, content}
      {:error, reason} -> {:error, "cannot read (#{reason})"}
    end
  end

  defp read_skill(path, dir, scope) do
    with {:ok, content} <- read(path),
         {:ok, %{name: name, description: description}, _body} <- parse(content) do
      {:ok, %Skill{name: name, description: description, path: path, dir: dir, scope: scope}}
    else
      {:error, reason} ->
        Logger.warning("skipping skill at #{path}: #{inspect(reason)}")
        :error
    end
  end

  @doc "Splits a `SKILL.md` into its validated frontmatter and markdown body."
  @spec parse(String.t()) ::
          {:ok, %{name: String.t(), description: String.t()}, String.t()} | {:error, String.t()}
  def parse("---\n" <> rest), do: parse_fenced(rest)
  def parse("---\r\n" <> rest), do: parse_fenced(rest)
  def parse(_), do: {:error, "missing frontmatter"}

  defp parse_fenced(rest) do
    with [yaml, body] <- String.split(rest, ~r/\r?\n---\r?\n/, parts: 2),
         {:ok, %{"name" => name, "description" => description}}
         when is_binary(name) and name != "" and is_binary(description) and description != "" <-
           YamlElixir.read_from_string(yaml) do
      {:ok, %{name: name, description: description}, body}
    else
      _ -> {:error, "invalid frontmatter"}
    end
  end
end
