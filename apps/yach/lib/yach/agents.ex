defmodule Yach.Agents do
  @moduledoc "Discovers agent definitions in precedence order, with built-in defaults and trusted project folders."

  require Logger

  alias Yach.Agent

  @doc """
  Agent directories for `cwd` and `home`, most specific first.

  `trusted?:` (default `Yach.ProjectTrust.trusted?/1`) decides whether the
  project folders are included; `plugin_dirs:` (default
  `Yach.Plugins.agent_dirs(cwd)`) follow home folders, then built-in definitions.
  Entries are `{scope, dir, plugin_id}`,
  where `plugin_id` is `nil` outside plugins.
  """
  @spec dirs(Path.t(), Path.t(), keyword()) :: [{Agent.scope(), Path.t(), String.t() | nil}]
  def dirs(cwd, home, opts \\ []) do
    cwd = Path.expand(cwd)
    home = Path.expand(home)

    project =
      if Keyword.get_lazy(opts, :trusted?, fn -> Yach.ProjectTrust.trusted?(cwd) end),
        do: [
          {:project_yach, Path.join(cwd, ".yach/agents"), nil},
          {:project_agents, Path.join(cwd, ".agents/agents"), nil}
        ],
        else: []

    plugins = Keyword.get_lazy(opts, :plugin_dirs, fn -> Yach.Plugins.agent_dirs(cwd) end)

    project ++
      [
        {:home_yach, Path.join(home, ".yach/agents"), nil},
        {:home_agents, Path.join(home, ".agents/agents"), nil}
      ] ++
      for({id, dir} <- plugins, do: {:plugin, dir, id}) ++
      [{:builtin, Application.app_dir(:yach, "priv/agents"), nil}]
  end

  @doc "Lists the agents visible from `cwd`; `home:` defaults to the user's home, other options as `dirs/3`."
  @spec list(Path.t(), keyword()) :: [Agent.t()]
  def list(cwd, opts \\ []) do
    home = Keyword.get(opts, :home, System.user_home!())
    cwd |> dirs(home, opts) |> scan() |> Enum.uniq_by(& &1.name)
  end

  @doc "Reads every agent in `dirs`, entries shaped as those of `dirs/3`, keeping their order."
  @spec scan([{Agent.scope(), Path.t(), String.t() | nil}]) :: [Agent.t()]
  def scan(dirs) do
    for {scope, dir, plugin} <- dirs,
        path <- dir |> Path.join("*.md") |> Path.wildcard() |> Enum.sort(),
        File.regular?(path),
        {:ok, agent} <- [read_agent(path, scope)],
        do: %{agent | plugin: plugin}
  end

  @doc "Finds the agent named `name` visible from `cwd`; same options as `list/2`."
  @spec fetch(Path.t(), String.t(), keyword()) :: {:ok, Agent.t()} | :error
  def fetch(cwd, name, opts \\ []) do
    case Enum.find(list(cwd, opts), &(&1.name == name)) do
      nil -> :error
      agent -> {:ok, agent}
    end
  end

  defp read_agent(path, scope) do
    with {:ok, text} <- File.read(path),
         {:ok, metadata, body} <- Yach.Frontmatter.parse(text),
         {:ok, fields} <- parse_fields(metadata) do
      {:ok, struct!(Agent, Map.merge(fields, %{body: body, path: path, scope: scope}))}
    else
      error ->
        Logger.warning("skipping agent at #{path}: #{inspect(error)}")
        :error
    end
  end

  defp parse_fields(metadata) do
    fields =
      ~w(name description display_name color model effort mode max_turns idle_timeout budget_warning tools allowed_subagents isolation)a

    Enum.reduce_while(fields, {:ok, %{}}, &put_field(&1, &2, metadata))
  end

  defp put_field(field, {:ok, fields}, metadata) do
    case Map.fetch(metadata, Atom.to_string(field)) do
      :error when field in [:name, :description] ->
        {:halt, {:error, "missing #{field}"}}

      :error ->
        {:cont, {:ok, fields}}

      {:ok, value} ->
        case parse_field(field, value) do
          {:ok, parsed} -> {:cont, {:ok, Map.put(fields, field, parsed)}}
          :error -> {:halt, {:error, "invalid #{field}"}}
        end
    end
  end

  defp parse_field(field, nil)
       when field in [
              :display_name,
              :color,
              :model,
              :effort,
              :mode,
              :max_turns,
              :idle_timeout,
              :budget_warning
            ],
       do: {:ok, nil}

  defp parse_field(field, value) when field in [:name, :description] and is_binary(value) do
    if String.trim(value) != "", do: {:ok, value}, else: :error
  end

  defp parse_field(:model, value) when is_binary(value) do
    case String.split(value, ":", parts: 2) do
      [provider, id] when provider != "" and id != "" -> {:ok, value}
      _ -> :error
    end
  end

  defp parse_field(field, value) when field in [:tools, :allowed_subagents] do
    values = if is_binary(value), do: String.split(value, ","), else: value

    if is_list(values) and Enum.all?(values, &is_binary/1),
      do: {:ok, Enum.map(values, &String.trim/1)},
      else: :error
  end

  defp parse_field(:idle_timeout, value) when is_binary(value) do
    case Regex.run(~r/^([1-9]\d*)([smh])$/, value) do
      [_, n, unit] ->
        {:ok,
         String.to_integer(n) * Map.fetch!(%{"s" => 1_000, "m" => 60_000, "h" => 3_600_000}, unit)}

      _ ->
        :error
    end
  end

  defp parse_field(:color, value) when is_binary(value) do
    if Regex.match?(~r/\A#[0-9a-fA-F]{6}\z/, value), do: {:ok, value}, else: :error
  end

  defp parse_field(field, value) when field in [:effort, :mode, :isolation] do
    choices =
      case field do
        :effort -> Yach.Session.reasoning_efforts()
        :mode -> [:ask, :auto, :yolo]
        :isolation -> [:none, :workspace]
      end

    case Enum.find(choices, &(Atom.to_string(&1) == value)) do
      nil -> :error
      atom -> {:ok, atom}
    end
  end

  defp parse_field(:max_turns, value) when is_integer(value) and value > 0, do: {:ok, value}

  defp parse_field(:budget_warning, value) when is_float(value) and value > 0 and value < 1,
    do: {:ok, value}

  defp parse_field(:display_name, value) when is_binary(value), do: {:ok, value}
  defp parse_field(_, _), do: :error
end
