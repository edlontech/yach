defmodule Yach.Repo.Migrations.CreateMcpServerLifecycles do
  use Ecto.Migration

  def change do
    create table(:mcp_server_lifecycles, primary_key: false) do
      add :scope_key, :string, primary_key: true
      add :server_id, :string, primary_key: true
      add :lifecycle, :string, null: false
    end
  end
end
