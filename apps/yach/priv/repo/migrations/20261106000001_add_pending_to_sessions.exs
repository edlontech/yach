defmodule Yach.Repo.Migrations.AddPendingToSessions do
  use Ecto.Migration

  def change do
    alter table(:sessions) do
      add :pending, :map
    end
  end
end
