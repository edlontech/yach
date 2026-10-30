defmodule Yach.Error.Invalid.AgentNotFound do
  @moduledoc "No agent definition with this name is visible from the session's project."
  use Splode.Error, fields: [:name], class: :invalid

  @type t() :: Exception.t()

  def message(%{name: name}), do: "Agent not found: #{name}"
end
