defmodule Yach.Store.TrustedProject do
  @moduledoc "A canonical project root whose config and skills Yach may load."
  use Ecto.Schema

  @primary_key {:root, :string, autogenerate: false}
  schema "trusted_projects" do
    field :trusted_at, :utc_datetime_usec
  end

  @type t :: %__MODULE__{}
end
