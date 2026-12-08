defmodule Yach.Skills do
  @moduledoc """
  Discovers Agent Skills on disk and loads their bodies.

  A skill is a folder with a `SKILL.md` whose YAML frontmatter has non-empty
  `name` and `description` strings; every other key is ignored. Folders are
  scanned from `dirs/3` in precedence order and the first skill with a given
  name wins. Project folders are skipped until the project is trusted, and
  ready plugins contribute their artifact skill folders last. Nothing is
  cached: every call reads the disk.

  Skills blacklisted through `set_enabled/2` are kept on disk but left out of
  `enabled/2`, so they never reach the system prompt listing and cannot be
  armed. `catalog/2` still reports them, with `enabled: false`, for the
  `/skill` picker that toggles them.

  `record_load/3` keeps a row per skill load, by the model or armed by the
  user, and `load_stats/0` sums them for the `/skill` picker.
  """

  require Logger

  alias Yach.Skill

  @doc """
  Skill directories for `cwd` and `home`, most specific first.

  `trusted?:` (default `Yach.ProjectTrust.trusted?/1`) decides whether the
  project folders are included; `plugin_dirs:` (default
  `Yach.Plugins.skill_dirs/1`) are appended. Entries are `{scope, dir, plugin_id}`,
  where `plugin_id` is `nil` outside plugins.
  """
  @spec dirs(Path.t(), Path.t(), keyword()) :: [{Skill.scope(), Path.t(), String.t() | nil}]
  def dirs(cwd, home, opts \\ []) do
    cwd = Path.expand(cwd)
    home = Path.expand(home)

    project =
      if Keyword.get_lazy(opts, :trusted?, fn -> Yach.ProjectTrust.trusted?(cwd) end),
        do: [
          {:project_yach, Path.join(cwd, ".yach/skills"), nil},
          {:project_agents, Path.join(cwd, ".agents/skills"), nil}
        ],
        else: []

    plugins = Keyword.get_lazy(opts, :plugin_dirs, fn -> Yach.Plugins.skill_dirs(cwd) end)

    project ++
      [
        {:home_yach, Path.join(home, ".yach/skills"), nil},
        {:home_agents, Path.join(home, ".agents/skills"), nil}
      ] ++ for({id, dir} <- plugins, do: {:plugin, dir, id})
  end

  @doc "Lists the skills visible from `cwd`; `home:` defaults to the user's home, other options as `dirs/3`."
  @spec list(Path.t(), keyword()) :: [Skill.t()]
  def list(cwd, opts \\ []) do
    home = Keyword.get(opts, :home, System.user_home!())
    cwd |> dirs(home, opts) |> scan() |> Enum.uniq_by(& &1.name)
  end

  @doc "Reads every skill in `dirs`, entries shaped as those of `dirs/3`, keeping their order."
  @spec scan([{Skill.scope(), Path.t(), String.t() | nil}]) :: [Skill.t()]
  def scan(dirs) do
    for {scope, dir, plugin} <- dirs,
        skill_dir <- dir |> Path.join("*") |> Path.wildcard() |> Enum.sort(),
        path = Path.join(skill_dir, "SKILL.md"),
        File.regular?(path),
        {:ok, skill} <- [read_skill(path, skill_dir, scope)],
        do: %{skill | plugin: plugin}
  end

  @doc "Finds the skill named `name` visible from `cwd`; same options as `list/2`."
  @spec fetch(Path.t(), String.t(), keyword()) :: {:ok, Skill.t()} | :error
  def fetch(cwd, name, opts \\ []) do
    case Enum.find(list(cwd, opts), &(&1.name == name)) do
      nil -> :error
      skill -> {:ok, skill}
    end
  end

  @doc """
  Every skill visible from `cwd`, each marked `enabled:` from the blacklist in
  `Yach.Store.list_disabled_skills/0`; `disabled:` overrides that list. Other
  options as `list/2`.
  """
  @spec catalog(Path.t(), keyword()) :: [Skill.t()]
  def catalog(cwd, opts \\ []) do
    disabled =
      opts
      |> Keyword.get_lazy(:disabled, &Yach.Store.list_disabled_skills/0)
      |> MapSet.new()

    for skill <- list(cwd, opts), do: %{skill | enabled: not MapSet.member?(disabled, skill.name)}
  end

  @doc "Skills visible from `cwd` that are not blacklisted; options as `catalog/2`."
  @spec enabled(Path.t(), keyword()) :: [Skill.t()]
  def enabled(cwd, opts \\ []), do: Enum.filter(catalog(cwd, opts), & &1.enabled)

  @doc "Blacklists or unblacklists the skill named `name`; `:ok` either way."
  @spec set_enabled(String.t(), boolean()) :: :ok
  def set_enabled(name, enabled?), do: Yach.Store.set_skill_enabled(name, enabled?)

  @doc """
  Records one load of the skill named `name`. Never raises or exits: a failed
  write is logged and still returns `:ok`, so the load itself is unaffected.
  """
  @spec record_load(String.t(), :model | :user, %{session_id: String.t() | nil, cwd: Path.t()}) ::
          :ok
  def record_load(name, source, attribution) do
    Yach.Store.insert_skill_load(%{
      name: name,
      source: Atom.to_string(source),
      session_id: attribution.session_id,
      cwd: attribution.cwd
    })
  rescue
    error ->
      Logger.warning("skill load not recorded: " <> inspect(error.__struct__))
      :ok
  catch
    kind, _reason ->
      Logger.warning("skill load not recorded: #{kind}")
      :ok
  end

  @doc "Load counts and latest load time per skill name; skills never loaded are absent."
  @spec load_stats() :: %{String.t() => Yach.Store.skill_load_stats()}
  def load_stats, do: Yach.Store.skill_load_stats()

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
  def parse("---\n" <> _ = text), do: parse_frontmatter(text)
  def parse("---\r\n" <> _ = text), do: parse_frontmatter(text)
  def parse(_), do: {:error, "missing frontmatter"}

  defp parse_frontmatter(text) do
    case Yach.Frontmatter.parse(text) do
      {:ok, %{"name" => name, "description" => description}, body}
      when is_binary(name) and name != "" and is_binary(description) and description != "" ->
        {:ok, %{name: name, description: description}, body}

      _ ->
        {:error, "invalid frontmatter"}
    end
  end
end
