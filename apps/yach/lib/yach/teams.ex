defmodule Yach.Teams do
  @moduledoc """
  Supervises one `Yach.Team.Server` per team, started on first use.

  Each team server runs under its own temporary supervisor, so a team that
  crashes is restarted and rebuilds its state from the Store, and one that
  crash-loops past its restart intensity takes down only its own supervisor,
  never `Yach.Teams` or other teams. A team server that stops because its
  root session stopped is not restarted, and its supervisor stops with it.
  """
  use DynamicSupervisor

  alias Yach.Session.Registry

  @doc "Starts the dynamic supervisor for team supervision trees, registered under its module name."
  def start_link(opts), do: DynamicSupervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts), do: DynamicSupervisor.init(strategy: :one_for_one)

  @doc "The running server for `team_id`, started if needed."
  @spec ensure(String.t()) :: pid()
  def ensure(team_id) do
    with nil <- Registry.whereis({:team, team_id}) do
      case DynamicSupervisor.start_child(__MODULE__, team_spec(team_id)) do
        {:ok, _sup} -> Registry.whereis({:team, team_id})
        {:error, {:shutdown, {:failed_to_start_child, _, {:already_started, pid}}}} -> pid
      end
    end
  end

  defp team_spec(team_id) do
    server = Supervisor.child_spec({Yach.Team.Server, team_id}, significant: true)

    %{
      id: team_id,
      start:
        {Supervisor, :start_link,
         [[server], [strategy: :one_for_one, auto_shutdown: :any_significant]]},
      restart: :temporary,
      type: :supervisor
    }
  end
end
