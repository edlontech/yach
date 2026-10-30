defmodule Yach.Error.Plugin.CallbackTimeout do
  @moduledoc "A plugin callback exceeded its deadline and was killed."
  use Splode.Error, fields: [:callback_id, :timeout], class: :plugin

  @type t() :: Exception.t()

  def message(%{callback_id: id, timeout: timeout}),
    do: "Plugin callback #{id} timed out after #{timeout} ms"
end
