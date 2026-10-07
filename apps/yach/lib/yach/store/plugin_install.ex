defmodule Yach.Store.PluginInstall do
  @moduledoc """
  One installed plugin for one scope: its normalized source, the immutable
  artifact digest and the manifest read when it was built.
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
    field :sdk_version, :string
    field :wire_version, :integer
    field :yach_version, :string
    field :updated_at, :utc_datetime_usec
  end

  @type t :: %__MODULE__{}

  @fields [
    :scope_key,
    :plugin_id,
    :source,
    :artifact_digest,
    :manifest,
    :sdk_version,
    :wire_version,
    :yach_version
  ]

  def changeset(install, attrs) do
    install
    |> cast(attrs, @fields)
    |> validate_required(@fields)
    |> put_change(:updated_at, DateTime.utc_now())
  end
end
