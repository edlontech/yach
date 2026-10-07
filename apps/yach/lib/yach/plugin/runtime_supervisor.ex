defmodule Yach.Plugin.RuntimeSupervisor do
  @moduledoc """
  The plugin subtree: build and bootstrap tasks, one dynamic supervisor for
  node owners, and the catalog. `one_for_all` so a catalog crash also stops
  every node and the restarted catalog rebuilds routing from SQLite instead
  of trusting state it never saw. Sessions live outside this tree.
  """
  use Supervisor

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    children = [
      {Task.Supervisor, name: Yach.Plugin.Tasks},
      {DynamicSupervisor, name: Yach.Plugin.Nodes, strategy: :one_for_one},
      Yach.Plugins
    ]

    Supervisor.init(children, strategy: :one_for_all)
  end
end
