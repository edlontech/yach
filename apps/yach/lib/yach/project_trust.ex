defmodule Yach.ProjectTrust do
  @moduledoc """
  Records which project directories may have their project files loaded:
  plugins, MCP servers, hooks, permission rules, `AGENTS.md`, skills and agents.

  Trust attaches to a canonical directory path and survives changes to its
  contents. Granting is an explicit client action; nothing reachable from a
  plugin or the model calls `grant/1`. Callers reload the plugin catalog after
  `revoke/1` so that project's nodes stop and its contributions disappear.
  """

  alias Yach.Store

  @gated [
    ".yach/plugins.exs",
    ".yach/mcp.exs",
    ".yach/hooks.json",
    ".mcp.json",
    ".yach/permissions.cedar",
    "AGENTS.md",
    ".yach/skills",
    ".agents/skills",
    ".yach/agents",
    ".agents/agents"
  ]

  @doc """
  True when `path` holds a trust-gated project file and is not yet trusted,
  so a client should ask the user before those files take effect.
  """
  @spec needs_prompt?(Path.t()) :: boolean()
  def needs_prompt?(path) do
    Enum.any?(@gated, &File.exists?(Path.join(path, &1))) and not trusted?(path)
  end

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

  @doc """
  The catalog scope keys a session at `path` sees: `"global"`, plus the
  project's own key once it is trusted.
  """
  @spec scope_keys(Path.t()) :: [String.t()]
  def scope_keys(path) do
    if trusted?(path), do: ["global", scope_key(path)], else: ["global"]
  end

  @doc "Returns whether the canonical project directory is trusted; invalid directories are not trusted."
  @spec trusted?(Path.t()) :: boolean()
  def trusted?(path) do
    case canonical_root(path) do
      {:ok, root} -> Store.trusted?(root)
      {:error, _} -> false
    end
  end

  @doc "Persists trust for the canonical project directory, returning `:ok` or a path or storage error."
  @spec grant(Path.t()) :: :ok | {:error, term()}
  def grant(path) do
    with {:ok, root} <- canonical_root(path), do: Store.trust(root)
  end

  @doc "Removes trust for the canonical project directory, returning `:ok` or a path or storage error."
  @spec revoke(Path.t()) :: :ok | {:error, term()}
  def revoke(path) do
    with {:ok, root} <- canonical_root(path), do: Store.untrust(root)
  end
end
