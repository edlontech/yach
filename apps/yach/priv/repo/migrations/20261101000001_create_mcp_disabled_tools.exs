defmodule Yach.Repo.Migrations.CreateMcpDisabledTools do
  use Ecto.Migration

  def change do
    create table(:mcp_disabled_tools, primary_key: false) do
      add :scope_key, :string, primary_key: true
      add :server_id, :string, primary_key: true
      add :tool_name, :string, primary_key: true
    end
  end
end
