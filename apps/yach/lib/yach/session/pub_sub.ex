defmodule Yach.Session.PubSub do
  @moduledoc """
  Delivers session events to every subscribed client, independently of server restarts.

  Backed by Phoenix.PubSub under the name `Yach.PubSub` with one topic per
  session. Local subscribers are messaged directly from the broadcasting
  process, so events from one session server arrive in the order it sent them.
  """

  @doc "Supervision spec for the `Yach.PubSub` instance."
  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(_opts), do: Phoenix.PubSub.child_spec(name: Yach.PubSub)

  @doc "Subscribes the caller to the events of session `id`."
  @spec subscribe(String.t()) :: :ok
  def subscribe(id), do: Phoenix.PubSub.subscribe(Yach.PubSub, topic(id))

  @doc "Unsubscribes the caller from the events of session `id`."
  @spec unsubscribe(String.t()) :: :ok
  def unsubscribe(id), do: Phoenix.PubSub.unsubscribe(Yach.PubSub, topic(id))

  @doc "Delivers `event` to every subscriber of session `id`."
  @spec broadcast(String.t(), Yach.Event.t()) :: :ok
  def broadcast(id, %Yach.Event{} = event),
    do: Phoenix.PubSub.broadcast(Yach.PubSub, topic(id), event)

  defp topic(id), do: "session:" <> id
end
