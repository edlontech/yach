defmodule Yach.DataCase do
  @moduledoc "SQL sandbox setup for tests that exercise persistent sessions."
  use ExUnit.CaseTemplate

  setup _tags do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Yach.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Yach.Repo, {:shared, self()})
    :ok
  end
end
