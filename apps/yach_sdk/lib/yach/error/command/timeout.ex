defmodule Yach.Error.Command.Timeout do
  @moduledoc "A command exceeded its allotted time."
  use Splode.Error, fields: [:name, :timeout], class: :command

  @type t() :: Exception.t()

  def message(%{name: name, timeout: timeout}),
    do: "Command /#{name} timed out after #{timeout} ms"
end
