defmodule Yach.Store.PanelStructure do
  @moduledoc """
  One reusable panel structure in one scope: its title, the instruction the
  model keeps it by, its typed fields, and optional source and actions as
  `Yach.Panel.structure/1` returns them.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  schema "panel_structures" do
    field :scope_key, :string, primary_key: true
    field :name, :string, primary_key: true
    field :title, :string
    field :instruction, :string
    field :fields, {:array, :map}
    field :source, :map
    field :actions, {:array, :map}
    field :updated_at, :utc_datetime_usec
  end

  @type t :: %__MODULE__{}

  @required_fields [:scope_key, :name, :title, :instruction, :fields]

  @doc "Validates and timestamps a structure change."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(structure, attrs) do
    structure
    |> cast(attrs, @required_fields ++ [:source, :actions], empty_values: [])
    |> validate_required(@required_fields)
    |> put_change(:updated_at, DateTime.utc_now())
  end
end
