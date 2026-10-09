defmodule Yach.Skills do
  @moduledoc """
  Discovers Agent Skills on disk and loads their bodies.

  A skill is a folder with a `SKILL.md` whose YAML frontmatter has non-empty
  `name` and `description` strings; every other key is ignored. Folders are
  scanned from `dirs/3` in precedence order and the first skill with a given
  name wins. Project folders are skipped until the project is trusted, and
  ready plugins contribute their artifact skill folders last. Nothing is
  cached: every call reads the disk.
  """

  require Logger

  alias Yach.Skill

  @doc """
  Skill directories for `cwd` and `home`, most specific first.

  `trusted?:` (default `Yach.ProjectTrust.trusted?/1`) decides whether the
  project folders are included; `plugin_dirs:` (default
  `Yach.Plugins.skill_dirs/1`) are appended as `{:plugin, dir, plugin_id}`.
  """
  @spec dirs(Path.t(), Path.t(), keyword()) ::
          [{Skill.scope(), Path.t()} | {:plugin, Path.t(), String.t()}]
  def dirs(cwd, home, opts \\ []) do
    cwd = Path.expand(cwd)
    home = Path.expand(home)

    project =
      if Keyword.get_lazy(opts, :trusted?, fn -> Yach.ProjectTrust.trusted?(cwd) end),
        do: [
          {:project_yach, Path.join(cwd, ".yach/skills")},
          {:project_agents, Path.join(cwd, ".agents/skills")}
        ],
        else: []

    plugins = Keyword.get_lazy(opts, :plugin_dirs, fn -> Yach.Plugins.skill_dirs(cwd) end)

    project ++
      [
        {:home_yach, Path.join(home, ".yach/skills")},
        {:home_agents, Path.join(home, ".agents/skills")}
      ] ++ for({id, dir} <- plugins, do: {:plugin, dir, id})
  end

  @doc "Lists the skills visible from `cwd`; `home:` defaults to the user's home, other options as `dirs/3`."
  @spec list(Path.t(), keyword()) :: [Skill.t()]
  def list(cwd, opts \\ []) do
    home = Keyword.get(opts, :home, System.user_home!())

    for(
      entry <- dirs(cwd, home, opts),
      {scope, dir, plugin} = source(entry),
      skill_dir <- dir |> Path.join("*") |> Path.wildcard() |> Enum.sort(),
      path = Path.join(skill_dir, "SKILL.md"),
      File.regular?(path),
      {:ok, skill} <- [read_skill(path, skill_dir, scope)],
      do: %{skill | plugin: plugin}
    )
    |> Enum.uniq_by(& &1.name)
  end

  defp source({:plugin, dir, plugin}), do: {:plugin, dir, plugin}
  defp source({scope, dir}), do: {scope, dir, nil}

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
