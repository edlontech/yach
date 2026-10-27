defmodule Yach.Repo.Migrations.CreateUsageRecords do
  use Ecto.Migration

  def change do
    create table(:usage_records) do
      add :session_id, :string
      add :cwd, :string, null: false
      add :model, :string, null: false
      add :kind, :string, null: false
      add :input_tokens, :integer, null: false, default: 0
      add :output_tokens, :integer, null: false, default: 0
      add :cache_read_tokens, :integer, null: false, default: 0
      add :cache_write_tokens, :integer, null: false, default: 0
      add :reasoning_tokens, :integer, null: false, default: 0
      add :cost, :float
      add :plan, :boolean, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:usage_records, [:inserted_at])
  end
end
