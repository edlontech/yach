defmodule Yach.Error.Plugin.Unavailable do
  @moduledoc "Plugin policy for this scope is not ready, so the action fails closed."
  use Splode.Error, fields: [:reason], class: :plugin

  @type t() :: Exception.t()

  def message(%{reason: reason}), do: "Plugin policy unavailable: #{reason}"
end
