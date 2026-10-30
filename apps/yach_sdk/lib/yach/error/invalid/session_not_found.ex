defmodule Yach.Error.Invalid.SessionNotFound do
  @moduledoc "The requested session does not exist or is not running."
  use Splode.Error, fields: [:session_id], class: :invalid

  @type t() :: Exception.t()

  def message(%{session_id: id}), do: "Session not found: #{id}"
end
