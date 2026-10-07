defmodule Yach.Error.Tool.Crashed do
  @moduledoc "A tool task exited unexpectedly."
  use Splode.Error, fields: [:name, :reason], class: :tool

  def message(%{name: name, reason: reason}), do: "Tool #{name} crashed: #{inspect(reason)}"
end
