defmodule Yach.MCP.Supervisor do
  @moduledoc """
  Supervises MCP clients, server owners, HTTP pools and the catalog.

  The MCP subtree: the Finch pool streamable HTTP clients and OAuth discovery
  use (Anubis does not start one), the Quiver pool for OAuth token and
  registration requests (`Yach.MCP.OAuth.HTTP`), the registry naming owners and clients, one dynamic supervisor
  for Anubis client trees, one for `Yach.MCP.Server` owners, and the catalog.
  `one_for_all` so no owner outlives the registry, client supervisor or
  catalog it depends on. A restarted catalog starts empty: MCP tools fail
  closed until the next `Yach.MCP.Catalog.reload/1` (session start, project
  trust, `/mcp reload` or `/plugins reload`) rebuilds it from config and SQLite.
  """
  use Supervisor

  @doc "Starts the MCP supervision tree, registered under its module name."
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    children = [
      {Finch, name: Anubis.Finch},
      {Quiver.Supervisor, name: Yach.MCP.Quiver},
      {Registry, keys: :unique, name: Yach.MCP.Registry},
      {DynamicSupervisor, name: Yach.MCP.ClientSupervisor, strategy: :one_for_one},
      {DynamicSupervisor, name: Yach.MCP.ServerSupervisor, strategy: :one_for_one},
      Yach.MCP.Catalog
    ]

    Supervisor.init(children, strategy: :one_for_all)
  end
end
