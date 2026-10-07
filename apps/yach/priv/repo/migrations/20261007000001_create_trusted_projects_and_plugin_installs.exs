defmodule Yach.Repo.Migrations.CreateTrustedProjectsAndPluginInstalls do
  use Ecto.Migration

  def change do
    create table(:trusted_projects, primary_key: false) do
      add :root, :string, primary_key: true
      add :trusted_at, :utc_datetime_usec, null: false
    end

    create table(:plugin_installs, primary_key: false) do
      add :scope_key, :string, primary_key: true
      add :plugin_id, :string, primary_key: true
      add :source, :map, null: false
      add :artifact_digest, :string, null: false
      add :manifest, :map, null: false
      add :sdk_version, :string, null: false
      add :wire_version, :integer, null: false
      add :yach_version, :string, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end
  end
end
