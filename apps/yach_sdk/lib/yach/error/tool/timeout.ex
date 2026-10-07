defmodule Yach.Error.Tool.Timeout do
  @moduledoc "A tool exceeded its allotted time."
  use Splode.Error, fields: [:name, :timeout], class: :tool

  def message(%{name: name, timeout: timeout}), do: "Tool #{name} timed out after #{timeout} ms"
end
