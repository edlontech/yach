defmodule Yach.Repo.Migrations.AddPanelSources do
  use Ecto.Migration

  def change do
    alter table(:panel_structures) do
      add :source, :map
      add :actions, {:array, :map}
    end

    create table(:panel_grants, primary_key: false) do
      add :project_key, :string, primary_key: true, null: false
      add :name, :string, primary_key: true, null: false
      add :digest, :string, primary_key: true, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end
  end
end
