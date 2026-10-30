defmodule Yach.Error.Tool.Failed do
  @moduledoc "A tool returned an error."
  use Splode.Error, fields: [:name, :reason], class: :tool

  @type t() :: Exception.t()

  def message(%{name: name, reason: reason}), do: "Tool #{name} failed: #{inspect(reason)}"
end
