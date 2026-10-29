defmodule Yach.Repo.Migrations.AddTeamColumnsToSessions do
  use Ecto.Migration

  def change do
    alter table(:sessions) do
      add :team_id, :string
      add :parent_session_id, :string
      add :agent, :string
      add :handle, :string
      add :agent_config, :map
    end

    create index(:sessions, [:team_id])
    create index(:sessions, [:parent_session_id])
    create unique_index(:sessions, [:team_id, :handle])

    execute "UPDATE sessions SET team_id = id", "SELECT 1"
  end
end
