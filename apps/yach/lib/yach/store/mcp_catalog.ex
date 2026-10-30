defmodule Yach.Store.McpCatalog do
  @moduledoc """
  The cached tool catalog of one MCP server in one scope, as the server last
  reported it. `config_digest` ties the row to the declaration it was read
  with; `yach_version` is diagnostic only.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  schema "mcp_catalogs" do
    field :scope_key, :string, primary_key: true
    field :server_id, :string, primary_key: true
    field :config_digest, :string
    field :yach_version, :string
    field :server_info, :map
    field :tools, {:array, :map}
    field :updated_at, :utc_datetime_usec
  end

  @type t :: %__MODULE__{}

  @fields [:scope_key, :server_id, :config_digest, :yach_version, :server_info, :tools]

  @doc "Validates and timestamps a catalog change."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(catalog, attrs) do
    catalog
    |> cast(attrs, @fields)
    |> validate_required(@fields)
    |> put_change(:updated_at, DateTime.utc_now())
  end
end
