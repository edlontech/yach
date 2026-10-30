defmodule Yach.Error.Invalid.SessionBusy do
  @moduledoc "A session cannot accept a prompt while a turn is active."
  use Splode.Error, fields: [:session_id], class: :invalid

  @type t() :: Exception.t()

  def message(%{session_id: id}), do: "Session #{id} is busy"
end
