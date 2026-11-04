defmodule Yach.Repo.Migrations.CreatePanels do
  use Ecto.Migration

  def change do
    create table(:panel_structures, primary_key: false) do
      add :scope_key, :string, primary_key: true
      add :name, :string, primary_key: true
      add :title, :string, null: false
      add :instruction, :string, null: false
      add :fields, {:array, :map}, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create table(:session_panels, primary_key: false) do
      add :session_id, :string, primary_key: true
      add :name, :string, primary_key: true
      add :position, :integer, null: false
      add :structure, :map, null: false
      add :values, :map, null: false
      add :updated_by, :string
      add :updated_at, :utc_datetime_usec, null: false
    end
  end
end
