defmodule Yach.SDK.Application do
  @moduledoc """
  Starts `Yach.SDK.Tasks`, the task supervisor that runs plugin callbacks on
  whichever node loads the SDK.
  """
  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link([{Task.Supervisor, name: Yach.SDK.Tasks}],
      strategy: :one_for_one,
      name: Yach.SDK.Supervisor
    )
  end
end
