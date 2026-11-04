defmodule Yach.Store.SessionPanel do
  @moduledoc """
  One panel active in a root session: the structure as it was when the panel
  was activated, the current field values, the last writer and the strip
  position.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  schema "session_panels" do
    field :session_id, :string, primary_key: true
    field :name, :string, primary_key: true
    field :position, :integer
    field :structure, :map
    field :values, :map
    field :updated_by, :string
    field :updated_at, :utc_datetime_usec
  end

  @type t :: %__MODULE__{}

  @required [:session_id, :name, :position, :structure, :values]

  @doc "Validates and timestamps a session panel change."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(panel, attrs) do
    panel
    |> cast(attrs, [:updated_by | @required])
    |> validate_required(@required)
    |> put_change(:updated_at, DateTime.utc_now())
  end
end
