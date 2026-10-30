defmodule Yach.Error.Invalid.MessageNotFound do
  @moduledoc "The message does not exist in the session's conversation tree."
  use Splode.Error, fields: [:message_id], class: :invalid

  @type t() :: Exception.t()

  def message(%{message_id: id}), do: "Message not found: #{id}"
end
