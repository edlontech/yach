defmodule Yach.Session.Supervisor do
  @moduledoc "Restarts a session server, its isolated tasks and its background jobs together."
  use Supervisor

  alias Yach.Session.Registry

  @doc "Starts the session supervision tree, registered under the session id."
  def start_link(opts) do
    session = Keyword.fetch!(opts, :session)
    Supervisor.start_link(__MODULE__, opts, name: Registry.via({:supervisor, session.id}))
  end

  @doc "Returns a temporary child specification so a stopped session tree is not restarted by its parent."
  def child_spec(opts), do: super(opts) |> Map.put(:restart, :temporary)

  @impl true
  def init(opts) do
    session = Keyword.fetch!(opts, :session)

    children = [
      {Task.Supervisor, name: Registry.via({:tasks, session.id})},
      {Yach.Session.Jobs, opts},
      {Yach.Session.Server, opts}
    ]

    Supervisor.init(children, strategy: :one_for_all)
  end
end
