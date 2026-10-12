defmodule Yach.Repo.Migrations.CreateMcpCatalogs do
  use Ecto.Migration

  def change do
    create table(:mcp_catalogs, primary_key: false) do
      add :scope_key, :string, primary_key: true
      add :server_id, :string, primary_key: true
      add :config_digest, :string, null: false
      add :yach_version, :string, null: false
      add :server_info, :map, null: false
      add :tools, {:array, :map}, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end
  end
end
