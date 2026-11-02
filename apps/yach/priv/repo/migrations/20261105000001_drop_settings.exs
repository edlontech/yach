defmodule Yach.Repo.Migrations.DropSettings do
  use Ecto.Migration

  # Settings moved to ~/.yach/settings.exs.
  def up, do: drop(table(:settings))

  def down do
    create table(:settings, primary_key: false) do
      add :key, :string, primary_key: true
      add :value, :string, null: false
    end
  end
end
