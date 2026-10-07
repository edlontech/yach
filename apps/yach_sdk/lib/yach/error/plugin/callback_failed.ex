defmodule Yach.Error.Plugin.CallbackFailed do
  @moduledoc "A plugin callback returned an error, crashed or returned the wrong shape."
  use Splode.Error, fields: [:callback_id, :code, :message], class: :plugin

  def message(%{callback_id: id, code: code, message: message}),
    do: "Plugin callback #{id} failed (#{code}): #{message}"
end
