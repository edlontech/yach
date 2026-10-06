defmodule Yach.Repo.Migrations.CreateSessionsAndMessages do
  use Ecto.Migration

  def change do
    create table(:sessions, primary_key: false) do
      add :id, :string, primary_key: true
      add :root_session_id, :string, null: false
      add :model, :string, null: false
      add :system_prompt, :text
      add :cwd, :string, null: false
      add :head_message_id, :string
      timestamps(type: :utc_datetime_usec)
    end

    create index(:sessions, [:root_session_id])

    create table(:messages, primary_key: false) do
      add :id, :string, primary_key: true
      add :session_id, references(:sessions, type: :string), null: false
      add :parent_id, references(:messages, type: :string)
      add :message, :map, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:messages, [:session_id])
    create index(:messages, [:parent_id])
  end
end
