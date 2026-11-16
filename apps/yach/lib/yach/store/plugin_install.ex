defmodule Yach.Store.PluginInstall do
  @moduledoc """
  One installed plugin for one scope: its normalized source, the immutable
  artifact digest and the manifest read when it was built. `yach_version` is
  diagnostic only; the wire version checked at boot decides compatibility.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  schema "plugin_installs" do
    field :scope_key, :string, primary_key: true
    field :plugin_id, :string, primary_key: true
    field :source, :map
    field :artifact_digest, :string
    field :manifest, :map
    field :yach_version, :string
    field :updated_at, :utc_datetime_usec
  end

  @type t :: %__MODULE__{}

  @fields [:scope_key, :plugin_id, :source, :artifact_digest, :manifest, :yach_version]

  @doc "Validates and timestamps a plugin install change."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(install, attrs) do
    install
    |> cast(attrs, @fields)
    |> validate_required(@fields)
    |> put_change(:updated_at, DateTime.utc_now())
  end
end
