defmodule Yach.Error.Tool.UnknownTool do
  @moduledoc "The model requested an unregistered tool."
  use Splode.Error, fields: [:name], class: :tool

  @type t() :: Exception.t()

  def message(%{name: name}), do: "Unknown tool: #{name}"
end
