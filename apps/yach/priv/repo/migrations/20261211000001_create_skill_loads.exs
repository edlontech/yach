defmodule Yach.Repo.Migrations.CreateSkillLoads do
  use Ecto.Migration

  def change do
    create table(:skill_loads) do
      add :name, :string, null: false
      add :source, :string, null: false
      add :session_id, :string
      add :cwd, :string, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end
  end
end
