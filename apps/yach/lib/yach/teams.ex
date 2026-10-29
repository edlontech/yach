defmodule Yach.Teams do
  @moduledoc """
  Supervises one `Yach.Team.Server` per team, started on first use.

  A team server that crashes is restarted and rebuilds its state from the
  Store; one that stops because its root session stopped is not.
  """
  use DynamicSupervisor

  alias Yach.Session.Registry

  def start_link(opts), do: DynamicSupervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts), do: DynamicSupervisor.init(strategy: :one_for_one)

  @doc "The running server for `team_id`, started if needed."
  @spec ensure(String.t()) :: pid()
  def ensure(team_id) do
    with nil <- Registry.whereis({:team, team_id}) do
      case DynamicSupervisor.start_child(__MODULE__, {Yach.Team.Server, team_id}) do
        {:ok, pid} -> pid
        {:error, {:already_started, pid}} -> pid
      end
    end
  end
end
