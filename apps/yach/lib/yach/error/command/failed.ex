defmodule Yach.Error.Command.Failed do
  @moduledoc "A command returned an error or an unexpected value."
  use Splode.Error, fields: [:name, :reason], class: :command

  def message(%{name: name, reason: reason}), do: "Command /#{name} failed: #{inspect(reason)}"
end
