defmodule Yach.Panels do
  @moduledoc """
  The catalog of reusable panel structures, by scope.

  A session at `cwd` sees the global structures and, once the project is
  trusted, the project's own; a project structure hides a global one with the
  same name, as `mcp.exs` ids do. `define/3` takes a structure that
  `Yach.Panel.structure/1` already validated.
  """

  alias Yach.Panel
  alias Yach.Plugins
  alias Yach.ProjectTrust
  alias Yach.Store

  @type entry :: %{structure: Panel.structure(), scope: :global | :project}

  @doc "Stores `structure` in `scope`; `:project` needs the project at `cwd` trusted."
  @spec define(Path.t(), :global | :project, Panel.structure()) :: :ok | {:error, String.t()}
  def define(cwd, scope, structure) do
    with {:ok, scope_key} <- scope_key(cwd, scope),
         {:ok, _row} <-
           Store.upsert_panel_structure(%{
             scope_key: scope_key,
             name: structure["name"],
             title: structure["title"],
             instruction: structure["instruction"],
             fields: structure["fields"]
           }) do
      :ok
    else
      {:error, %Ecto.Changeset{} = changeset} ->
        {:error, "invalid structure: #{inspect(changeset.errors)}"}

      {:error, _reason} = error ->
        error
    end
  end

  @doc "The structures visible from `cwd`, sorted by name."
  @spec list(Path.t()) :: [entry()]
  def list(cwd) do
    cwd
    |> Plugins.scope_keys()
    |> Store.list_panel_structures()
    |> Enum.map(&entry/1)
    # Project entries come last, so they win in the map.
    |> Enum.sort_by(&(&1.scope == :project))
    |> Map.new(&{&1.structure["name"], &1})
    |> Map.values()
    |> Enum.sort_by(& &1.structure["name"])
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
    %{
      scope: if(row.scope_key == "global", do: :global, else: :project),
      structure: %{
        "name" => row.name,
        "title" => row.title,
        "instruction" => row.instruction,
        "fields" => row.fields
      }
    }
  end

  defp scope_key(_cwd, :global), do: {:ok, "global"}

  defp scope_key(cwd, :project) do
    if ProjectTrust.trusted?(cwd),
      do: {:ok, ProjectTrust.scope_key(cwd)},
      else: {:error, "project not trusted; use scope global"}
  end
end
