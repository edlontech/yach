defmodule Yach.SDK do
  @moduledoc """
  Version information for the plugin SDK.

  `version/0` is the SDK's own semver, as resolved by the plugin's dependency
  tree. `wire_version/0` is the integer protocol version of the data that
  crosses the node boundary; the host refuses a plugin whose wire version it
  does not speak.
  """

  @doc "The SDK's own semantic version."
  @spec version() :: String.t()
  def version, do: :yach_sdk |> Application.spec(:vsn) |> to_string()

  @doc "The wire protocol version the host and plugin must agree on."
  @spec wire_version() :: 3
  def wire_version, do: 3
end
