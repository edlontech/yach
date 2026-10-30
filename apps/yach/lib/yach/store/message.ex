defmodule Yach.Store.Message do
  @moduledoc "A message and its position in a session's history tree."
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :string, autogenerate: false}
  schema "messages" do
    field :session_id, :string
    field :parent_id, :string
    field :message, Yach.Store.Types.SycophantMessage
    timestamps(updated_at: false, type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @doc "Validates a message row."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(message, attrs) do
    message
    |> cast(attrs, [:id, :session_id, :parent_id, :message])
    |> validate_required([:id, :session_id, :message])
  end
end
