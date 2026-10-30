defmodule Yach.Error.Invalid.NothingToCompact do
  @moduledoc "A session has no history eligible for compaction."
  use Splode.Error, fields: [:session_id], class: :invalid

  @type t() :: Exception.t()

  def message(%{session_id: id}), do: "Session #{id} has nothing to compact"
end
