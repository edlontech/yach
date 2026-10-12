defmodule Yach.MCP.Supervisor do
  @moduledoc """
  The MCP subtree: the Finch pool streamable HTTP clients use (Anubis does not
  start one), the registry naming owners and clients, one dynamic supervisor
  for Anubis client trees and one for `Yach.MCP.Server` owners. `one_for_all`
  so no owner outlives the registry or client supervisor it depends on.
  """
  use Supervisor

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    children = [
      {Finch, name: Anubis.Finch},
      {Registry, keys: :unique, name: Yach.MCP.Registry},
      {DynamicSupervisor, name: Yach.MCP.ClientSupervisor, strategy: :one_for_one},
      {DynamicSupervisor, name: Yach.MCP.ServerSupervisor, strategy: :one_for_one}
    ]

    Supervisor.init(children, strategy: :one_for_all)
  end
end
