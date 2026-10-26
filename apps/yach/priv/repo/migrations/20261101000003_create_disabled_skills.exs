defmodule Yach.Repo.Migrations.CreateDisabledSkills do
  use Ecto.Migration

  def change do
    create table(:disabled_skills, primary_key: false) do
      add :name, :string, primary_key: true
    end
  end
end
