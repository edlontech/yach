defmodule Yach.Error.Hook.Timeout do
  @moduledoc "A blocking hook exceeded its timeout."
  use Splode.Error, fields: [:hook_id, :timeout], class: :hook

  @type t() :: Exception.t()

  def message(%{hook_id: id, timeout: timeout}), do: "Hook #{id} timed out after #{timeout} ms"
end
