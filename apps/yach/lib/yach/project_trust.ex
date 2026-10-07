defmodule Yach.ProjectTrust do
  @moduledoc """
  Records which project directories may have their `.yach/plugins.exs`
  evaluated and their skills loaded.

  Trust attaches to a canonical directory path and survives changes to its
  contents. Granting is an explicit client action; nothing reachable from a
  plugin or the model calls `grant/1`. Callers reload the plugin catalog after
  `revoke/1` so that project's nodes stop and its contributions disappear.
  """

  alias Yach.Store

  @doc "Resolves `path` through symlinks and requires an existing directory."
  @spec canonical_root(Path.t()) :: {:ok, Path.t()} | {:error, :not_a_directory}
  def canonical_root(path) do
    with {:ok, resolved} <- Yach.Path.resolve(path, File.cwd!()),
         true <- File.dir?(resolved) do
      {:ok, resolved}
    else
      _ -> {:error, :not_a_directory}
    end
  end

  @doc "The catalog scope key for the project at `path`."
  @spec scope_key(Path.t()) :: String.t()
  def scope_key(path) do
    case canonical_root(path) do
      {:ok, root} -> "project:" <> root
      {:error, _} -> "project:" <> Path.expand(path)
    end
  end

  @spec trusted?(Path.t()) :: boolean()
  def trusted?(path) do
    case canonical_root(path) do
      {:ok, root} -> Store.trusted?(root)
      {:error, _} -> false
    end
  end

  @spec grant(Path.t()) :: :ok | {:error, term()}
  def grant(path) do
    with {:ok, root} <- canonical_root(path), do: Store.trust(root)
  end

  @spec revoke(Path.t()) :: :ok | {:error, term()}
  def revoke(path) do
    with {:ok, root} <- canonical_root(path), do: Store.untrust(root)
  end
end
