defmodule Yach.Store.UsageRecord do
  @moduledoc """
  Tokens and cost of one provider call. `input_tokens` includes cache reads
  and writes and `output_tokens` includes reasoning, for every provider.
  A nil `cost` means the provider reported no price; `plan` marks calls
  covered by a subscription.
  """
  use Ecto.Schema
  import Ecto.Changeset

  schema "usage_records" do
    field :session_id, :string
    field :cwd, :string
    field :model, :string
    field :kind, :string
    field :input_tokens, :integer, default: 0
    field :output_tokens, :integer, default: 0
    field :cache_read_tokens, :integer, default: 0
    field :cache_write_tokens, :integer, default: 0
    field :reasoning_tokens, :integer, default: 0
    field :cost, :float
    field :plan, :boolean
    timestamps(updated_at: false, type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @doc "Validates a usage record."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(record, attrs) do
    record
    |> cast(attrs, [
      :session_id,
      :cwd,
      :model,
      :kind,
      :input_tokens,
      :output_tokens,
      :cache_read_tokens,
      :cache_write_tokens,
      :reasoning_tokens,
      :cost,
      :plan
    ])
    |> validate_required([:cwd, :model, :kind, :plan])
    |> validate_inclusion(:kind, ~w(turn compaction review))
  end
end
