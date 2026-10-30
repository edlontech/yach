defmodule Yach.Error.Command.Crashed do
  @moduledoc "A command task exited unexpectedly."
  use Splode.Error, fields: [:name, :reason], class: :command

  @type t() :: Exception.t()

  def message(%{name: name, reason: reason}), do: "Command /#{name} crashed: #{inspect(reason)}"
end
