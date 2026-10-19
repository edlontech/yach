defmodule Yach.Repo.Migrations.AddPermissionModeToSessions do
  use Ecto.Migration

  def change do
    alter table(:sessions) do
      add :permission_mode, :string
    end
  end
end
