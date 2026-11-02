defmodule Yach.Commands.Codemode do
  @moduledoc """
  `/codemode [on|off]`: turns the `codemode` tool on or off for every session,
  or toggles it with no argument. The choice is saved as the `tools.codemode`
  setting.
  """
  @behaviour Yach.Command

  @impl true
  def name, do: "codemode"

  @impl true
  def description, do: "turn the codemode script tool on or off"

  @impl true
  def call(args, context) do
    case String.trim(args) do
      "" -> set(context, not Yach.Tools.codemode?())
      "on" -> set(context, true)
      "off" -> set(context, false)
      _other -> {:error, "use /codemode on or off"}
    end
  end

  defp set(context, enabled?) do
    state = if enabled?, do: "on", else: "off"

    with :ok <- Yach.Tools.set_codemode(enabled?),
         :ok <- Yach.Settings.set("tools.codemode", state),
         do: Yach.UI.notify(context, "codemode #{state}")
  end
end
