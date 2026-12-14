defmodule Yach.Repo.Migrations.AddMemoryPromptToSessions do
  use Ecto.Migration

  def change do
    alter table(:sessions) do
      add :memory_prompt, :text
    end
  end
end
