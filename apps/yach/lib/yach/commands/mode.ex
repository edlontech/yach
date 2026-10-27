defmodule Yach.Commands.Mode do
  @moduledoc "`/permissions-mode [ask|auto|yolo]`: sets the permission mode, or cycles it with no argument."
  @behaviour Yach.Command
  alias Yach.Permissions.Mode

  @impl true
  def name, do: "permissions-mode"

  @impl true
  def description, do: "set the permission mode: ask, auto or yolo"

  @impl true
  def call(args, context) do
    parsed =
      case String.trim(args) do
        "" -> {:ok, Mode.next(Yach.Session.info(context.session_id).permission_mode)}
        text -> Mode.parse(text)
      end

    case parsed do
      {:ok, mode} -> Yach.Session.set_mode(context.session_id, mode)
      :error -> {:error, "unknown mode #{args}; use ask, auto or yolo"}
    end
  end
end
