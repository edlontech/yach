defmodule Yach.Error.Tool.Crashed do
  @moduledoc "A tool task exited unexpectedly."
  use Splode.Error, fields: [:name, :reason], class: :tool

  @type t() :: Exception.t()

  def message(%{name: name, reason: reason}), do: "Tool #{name} crashed: #{inspect(reason)}"
end
