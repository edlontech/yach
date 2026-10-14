defmodule Yach.Repo.Migrations.CreateAuthLeases do
  use Ecto.Migration

  def change do
    create table(:auth_leases, primary_key: false) do
      add :name, :string, primary_key: true
      add :owner, :string, null: false
      add :expires_at, :integer, null: false
    end
  end
end
