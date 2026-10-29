defmodule Yach.Commands.Team do
  @moduledoc "`/team <text>`: posts to the current session's team channel as operator."
  @behaviour Yach.Command

  @impl true
  def name, do: "team"

  @impl true
  def description, do: "post a message to the team channel"

  @impl true
  def call(args, context) do
    case String.trim(args) do
      "" ->
        {:error, "usage: /team <text>"}

      text ->
        with :ok <- Yach.Team.post(context.session_id, text, as: :operator),
             do: Yach.UI.notify(context, "posted to the team")
    end
  end
end
