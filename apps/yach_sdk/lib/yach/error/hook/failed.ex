defmodule Yach.Error.Hook.Failed do
  @moduledoc "A blocking hook crashed, errored or returned an invalid transformation."
  use Splode.Error, fields: [:hook_id, :reason], class: :hook

  @type t() :: Exception.t()

  def message(%{hook_id: id, reason: reason}) when is_binary(reason),
    do: "Hook #{id} failed: #{reason}"

  def message(%{hook_id: id, reason: reason}), do: "Hook #{id} failed: #{inspect(reason)}"
end
