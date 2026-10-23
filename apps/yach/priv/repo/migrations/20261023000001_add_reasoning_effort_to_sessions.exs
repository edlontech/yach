defmodule Yach.Repo.Migrations.AddReasoningEffortToSessions do
  use Ecto.Migration

  def change do
    alter table(:sessions) do
      add :reasoning_effort, :string
    end
  end
end
