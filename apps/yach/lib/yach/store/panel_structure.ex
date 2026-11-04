defmodule Yach.Store.PanelStructure do
  @moduledoc """
  One reusable panel structure in one scope: its title, the instruction the
  model keeps it by, and its typed fields as `Yach.Panel.structure/1` returns
  them.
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
    field :updated_at, :utc_datetime_usec
  end

  @type t :: %__MODULE__{}

  @fields [:scope_key, :name, :title, :instruction, :fields]

  @doc "Validates and timestamps a structure change."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(structure, attrs) do
    structure
    |> cast(attrs, @fields, empty_values: [])
    |> validate_required(@fields)
    |> put_change(:updated_at, DateTime.utc_now())
  end
end
