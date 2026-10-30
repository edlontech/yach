defmodule Yach.DataCase do
  @moduledoc "SQL sandbox setup for tests that exercise persistent sessions."
  use ExUnit.CaseTemplate
  alias Ecto.Adapters.SQL.Sandbox

  setup _tags do
    :ok = Sandbox.checkout(Yach.Repo)
    Sandbox.mode(Yach.Repo, {:shared, self()})
    :ok
  end
end
