defmodule Yach.Repo.Migrations.CreateDisabledPlugins do
  use Ecto.Migration

  def change do
    create table(:disabled_plugins, primary_key: false) do
      add :scope_key, :string, primary_key: true
      add :plugin_id, :string, primary_key: true
    end
  end
end
