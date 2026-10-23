defmodule Yach.Store.Session do
  @moduledoc "Persisted session metadata and current branch head."
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :string, autogenerate: false}
  schema "sessions" do
    field :root_session_id, :string
    field :model, :string
    field :permission_mode, :string
    field :reasoning_effort, :string
    field :system_prompt, :string
    field :cwd, :string
    field :head_message_id, :string
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  def changeset(session, attrs) do
    session
    |> cast(attrs, [
      :id,
      :root_session_id,
      :model,
      :permission_mode,
      :reasoning_effort,
      :system_prompt,
      :cwd,
      :head_message_id
    ])
    |> validate_required([:id, :root_session_id, :model, :cwd])
  end
end
