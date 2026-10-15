defmodule Yach.Tools.Todo do
  @moduledoc """
  The session's task list, for planning and tracking multi-step work.

  The tool only forwards its arguments to the session server, which applies
  them with `Yach.Todo` one call at a time, so parallel calls never lose an
  update. The server stores the list with the session history and shows it
  in the `"core"`/`"todo"` widget.
  """
  @behaviour Yach.Tool

  @default_wait 5_000

  @impl true
  def spec do
    ids = %{"type" => "array", "items" => %{"type" => "integer"}}
    status = %{"type" => "string", "enum" => ~w(pending in_progress completed deleted)}

    %Sycophant.Tool{
      name: "todo",
      description:
        "Track a task list for this session. Use it for work with three or more steps: " <>
          "create the plan up front (parallel create calls are fine), mark a task " <>
          "in_progress before starting it and completed as soon as it is done, usually one " <>
          "in progress at a time. blockedBy names tasks that must finish first. Actions: " <>
          "create (subject, description, activeForm, blockedBy, metadata), update (id plus " <>
          "any of subject, description, activeForm, status, addBlockedBy, removeBlockedBy, " <>
          "metadata; a null metadata value deletes that key), list (status, includeDeleted), " <>
          "get (id), delete (id), clear.",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "action" => %{
            "type" => "string",
            "enum" => ~w(create update list get delete clear)
          },
          "id" => %{"type" => "integer", "description" => "Task id"},
          "subject" => %{"type" => "string", "description" => "Short imperative title"},
          "description" => %{"type" => "string"},
          "activeForm" => %{
            "type" => "string",
            "description" => "Present-continuous label shown while in progress"
          },
          "status" => status,
          "blockedBy" => ids,
          "addBlockedBy" => ids,
          "removeBlockedBy" => ids,
          "metadata" => %{"type" => "object"},
          "includeDeleted" => %{"type" => "boolean"}
        },
        "required" => ["action"]
      },
      function: nil,
      strict: false
    }
  end

  @impl true
  def call(arguments, %{server: server} = context) do
    GenServer.call(server, {:todo, arguments}, wait(context))
  end

  defp wait(%{deadline_ms: deadline}) when is_integer(deadline),
    do: max(deadline - System.monotonic_time(:millisecond), 1)

  defp wait(_context), do: @default_wait
end
