defmodule Yach.Error.Command.UnknownCommand do
  @moduledoc "The user typed a slash command no owner has registered."
  use Splode.Error, fields: [:name], class: :command

  @type t() :: Exception.t()

  def message(%{name: name}), do: "unknown command /#{name}"
end
