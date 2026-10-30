defmodule Yach.Error.Tool.Interrupted do
  @moduledoc "An in-flight tool call was cancelled or its session crashed."
  use Splode.Error, fields: [:name], class: :tool

  @type t() :: Exception.t()

  def message(%{name: name}), do: "Tool #{name} interrupted"
end
