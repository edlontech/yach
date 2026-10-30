defmodule Yach.Error.Hook.Denied do
  @moduledoc "A blocking hook vetoed the action."
  use Splode.Error, fields: [:hook_id, :reason], class: :hook

  @type t() :: Exception.t()

  def message(%{hook_id: id, reason: reason}), do: "Denied by #{id}: #{reason}"
end
