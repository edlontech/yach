defmodule Yach.Store.PanelGrant do
  @moduledoc "An approved panel call, identified by its project, structure name and digest."
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  schema "panel_grants" do
    field :project_key, :string, primary_key: true
    field :name, :string, primary_key: true
    field :digest, :string, primary_key: true
    field :inserted_at, :utc_datetime_usec
  end

  @type t :: %__MODULE__{}

  @fields [:project_key, :name, :digest]

  @doc "Validates and timestamps a grant."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(grant, attrs) do
    grant
    |> cast(attrs, @fields)
    |> validate_required(@fields)
    |> put_change(:inserted_at, DateTime.utc_now())
  end
end
