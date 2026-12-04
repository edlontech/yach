defmodule Yach.Panels do
  @moduledoc """
  The catalog of reusable panel structures, by scope.

  A session at `cwd` sees the global structures and, once the project is
  trusted, the project's own; a project structure hides a global one with the
  same name, as `mcp.exs` ids do. `define/3` takes a structure that
  `Yach.Panel.structure/1` already validated.

  Ready plugins add the `panels` of their manifest, named
  `<plugin id>/<name>` so they never meet a stored structure (whose names
  have no `/`) or another plugin's. These carry `"plugin"` and `"writers"`
  (`"plugin"`, `"model"` or `"both"`); stored ones have neither and belong
  to the model.
  """

  alias Yach.Panel
  alias Yach.ProjectTrust
  alias Yach.Repo
  alias Yach.Store

  @type entry :: %{structure: Panel.structure(), scope: :global | :project | :plugin}

  @doc "Stores `structure` in `scope`; `:project` needs the project at `cwd` trusted."
  @spec define(Path.t(), :global | :project, Panel.structure()) :: :ok | {:error, String.t()}
  def define(cwd, scope, structure) do
    with {:ok, scope_key} <- scope_key(cwd, scope),
         {:ok, :ok} <- Repo.transact(fn -> store_definition(scope_key, structure) end) do
      :ok
    else
      {:error, %Ecto.Changeset{} = changeset} ->
        {:error, "invalid structure: #{inspect(changeset.errors)}"}

      {:error, _reason} = error ->
        error
    end
  end

  defp store_definition(scope_key, structure) do
    name = structure["name"]

    with {:ok, _row} <-
           Store.upsert_panel_structure(%{
             scope_key: scope_key,
             name: name,
             title: structure["title"],
             instruction: structure["instruction"],
             fields: structure["fields"],
             source: structure["source"],
             actions: structure["actions"]
           }) do
      kept = Panel.grant_keys(structure)
      {:ok, Store.prune_panel_grants(grant_projects(scope_key), name, kept)}
    end
  end

  @doc "Deletes a saved definition in `scope`, leaving active panel snapshots unchanged."
  @spec delete(Path.t(), :global | :project, String.t()) :: :ok | {:error, String.t()}
  def delete(cwd, scope, name) do
    with {:ok, scope_key} <- scope_key(cwd, scope),
         {:ok, :ok} <- Repo.transact(fn -> delete_definition(scope_key, name) end) do
      :ok
    else
      {:error, :not_found} -> {:error, "no #{scope} structure named #{name}"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp delete_definition(scope_key, name) do
    case Store.delete_panel_structure(scope_key, name) do
      :ok -> {:ok, Store.prune_panel_grants(grant_projects(scope_key), name, [])}
      :error -> {:error, :not_found}
    end
  end

  @doc ~S|Whether `call` run as `kind` (`"source"` or `"action"`) for `name` has been approved in the project at `cwd`.|
  @spec granted?(Path.t(), String.t(), String.t(), Panel.call()) :: boolean()
  def granted?(cwd, name, kind, call) do
    Store.panel_grant?(ProjectTrust.scope_key(cwd), name, Panel.grant_key(kind, call))
  end

  @doc ~S|Records approval of `call` run as `kind` (`"source"` or `"action"`) for `name` in the project at `cwd`.|
  @spec grant(Path.t(), String.t(), String.t(), Panel.call()) :: :ok
  def grant(cwd, name, kind, call) do
    Store.put_panel_grant(ProjectTrust.scope_key(cwd), name, Panel.grant_key(kind, call))
  end

  @doc "The structures visible from `cwd`, sorted by name."
  @spec list(Path.t()) :: [entry()]
  def list(cwd) do
    cwd
    |> ProjectTrust.scope_keys()
    |> Store.list_panel_structures()
    |> Enum.map(&entry/1)
    # Project entries come last, so they win in the map.
    |> Enum.sort_by(&(&1.scope == :project))
    |> Map.new(&{&1.structure["name"], &1})
    |> Map.values()
    |> Enum.concat(plugin_entries(cwd))
    |> Enum.sort_by(& &1.structure["name"])
  end

  @doc """
  The panels of plugin `id`'s wire `manifest` as structures, or the first
  invalid one. The host checks them when it installs the plugin. Plugin
  panels ignore `"source"` and `"actions"`.
  """
  @spec plugin_structures(String.t(), map()) :: {:ok, [Panel.structure()]} | {:error, String.t()}
  def plugin_structures(id, manifest) do
    Enum.reduce_while(manifest["panels"], {:ok, []}, fn entry, {:ok, acc} ->
      entry = if is_map(entry), do: Map.drop(entry, ["source", "actions"]), else: entry

      case Panel.structure(entry) do
        {:ok, structure} ->
          own = %{
            "name" => "#{id}/#{structure["name"]}",
            "plugin" => id,
            "writers" => entry["writers"]
          }

          {:cont, {:ok, acc ++ [Map.merge(structure, own)]}}

        {:error, reason} ->
          {:halt, {:error, "panel #{entry["name"]}: #{reason}"}}
      end
    end)
  end

  defp plugin_entries(cwd) do
    for %{status: :ready, id: id, manifest: manifest} <- Yach.Plugins.list(cwd),
        {:ok, structures} = plugin_structures(id, manifest),
        structure <- structures,
        do: %{structure: structure, scope: :plugin}
  end

  @doc "The structure called `name` visible from `cwd`."
  @spec fetch(Path.t(), String.t()) :: {:ok, Panel.structure()} | :error
  def fetch(cwd, name) do
    case Enum.find(list(cwd), &(&1.structure["name"] == name)) do
      nil -> :error
      entry -> {:ok, entry.structure}
    end
  end

  defp entry(row) do
    structure = %{
      "name" => row.name,
      "title" => row.title,
      "instruction" => row.instruction,
      "fields" => row.fields
    }

    structure =
      Enum.reduce([{"source", row.source}, {"actions", row.actions}], structure, fn
        {_key, nil}, acc -> acc
        {key, value}, acc -> Map.put(acc, key, value)
      end)

    %{scope: if(row.scope_key == "global", do: :global, else: :project), structure: structure}
  end

  defp grant_projects("global"), do: :all
  defp grant_projects(project_key), do: [project_key]

  defp scope_key(_cwd, :global), do: {:ok, "global"}

  defp scope_key(cwd, :project) do
    if ProjectTrust.trusted?(cwd),
      do: {:ok, ProjectTrust.scope_key(cwd)},
      else: {:error, "project not trusted; use scope global"}
  end
end
