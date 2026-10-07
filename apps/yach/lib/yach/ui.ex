defmodule Yach.UI do
  @moduledoc """
  Fire-and-forget UI calls available to commands.

  Each call is a cast to the session server named in the context, which
  broadcasts it to attached clients as a `:ui_notify` or `:ui_status` event.
  Routing through the server keeps it the only publisher of session events, so
  what a command shows and its `:command_finished` outcome arrive in order. A
  missing session drops the message; nothing here blocks or fails.
  """

  alias Yach.Session.Registry

  @doc "Shows `text` to the user as a transient notice in the transcript."
  @spec notify(Yach.Command.context(), String.t()) :: :ok
  def notify(%{session_id: id}, text), do: cast(id, {:ui, :notify, text})

  @doc "Sets the client's status line to `text`, or clears it with `nil`."
  @spec status(Yach.Command.context(), String.t() | nil) :: :ok
  def status(%{session_id: id}, text), do: cast(id, {:ui, :status, text})

  defp cast(id, message) do
    case Registry.whereis({:server, id}) do
      nil -> :ok
      pid -> GenStateMachine.cast(pid, message)
    end
  end
end
