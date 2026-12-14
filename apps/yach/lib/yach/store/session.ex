defmodule Yach.Store.Session do
  @moduledoc "Persisted session metadata and current branch head."
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :string, autogenerate: false}
  schema "sessions" do
    field :root_session_id, :string
    field :team_id, :string
    field :parent_session_id, :string
    field :agent, :string
    field :handle, :string
    field :agent_config, :map
    field :model, :string
    field :permission_mode, :string
    field :reasoning_effort, :string
    field :system_prompt, :string
    field :memory_prompt, :string
    field :cwd, :string
    field :head_message_id, :string
    field :pending, :map
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @doc "Validates a session row, defaulting the team to the session id."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(session, attrs) do
    changeset =
      cast(session, attrs, [
        :id,
        :root_session_id,
        :team_id,
        :parent_session_id,
        :agent,
        :handle,
        :agent_config,
        :model,
        :permission_mode,
        :reasoning_effort,
        :system_prompt,
        :cwd,
        :head_message_id
      ])

    changeset
    |> put_change(:team_id, get_field(changeset, :team_id) || get_field(changeset, :id))
    |> validate_required([:id, :root_session_id, :team_id, :model, :cwd])
    |> unique_constraint([:team_id, :handle])
  end
end
