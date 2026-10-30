defmodule Yach.Error.Unknown.Unknown do
  @moduledoc "An error outside the known Yach classes."
  use Splode.Error, fields: [:error], class: :unknown

  @type t() :: Exception.t()

  def message(%{error: error}) when is_binary(error), do: error
  def message(%{error: error}), do: "Unknown error: #{inspect(error)}"
end
