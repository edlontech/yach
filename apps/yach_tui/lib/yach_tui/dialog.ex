defmodule YachTui.Dialog do
  @moduledoc """
  The modal requests waiting for an answer, first in, first out.

  Confirm requests come from `:ui_request` events addressed to this client;
  the trust prompt is a local request with id `:trust`. Only `current/1` is
  shown; the rest wait behind it.
  """

  defstruct queue: []

  @type request :: %{
          request_id: reference() | :trust,
          kind: :confirm | :trust,
          prompt: String.t(),
          source: String.t()
        }
  @type t :: %__MODULE__{queue: [request()]}

  @doc "Queues `request` behind the ones already waiting."
  @spec push(t(), request()) :: t()
  def push(dialog, request), do: %{dialog | queue: dialog.queue ++ [request]}

  @doc "Removes the request with `id`, wherever it is in the queue."
  @spec close(t(), reference() | :trust) :: t()
  def close(dialog, id), do: %{dialog | queue: Enum.reject(dialog.queue, &(&1.request_id == id))}

  @doc "The request on screen, or `nil`."
  @spec current(t()) :: request() | nil
  def current(dialog), do: List.first(dialog.queue)
end
