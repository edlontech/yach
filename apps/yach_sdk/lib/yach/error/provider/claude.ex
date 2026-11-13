defmodule Yach.Error.Provider.Claude do
  @moduledoc "A Claude-plan request or sign-in failed."
  use Splode.Error, fields: [:reason], class: :provider

  @type reason :: :signed_out | :relogin | :refresh_failed | :invalid_version

  @type t :: %__MODULE__{reason: reason()}

  def message(%{reason: :signed_out}), do: "not signed in to Claude, run /login"
  def message(%{reason: :relogin}), do: "Claude sign-in expired, run /login"
  def message(%{reason: :refresh_failed}), do: "could not refresh Claude sign-in, try again"

  def message(%{reason: :invalid_version}),
    do: "YACH_CLAUDE_CODE_VERSION must be a bare X.Y.Z version, like 2.1.323"
end
