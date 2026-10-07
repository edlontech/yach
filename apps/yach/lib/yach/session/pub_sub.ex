defmodule Yach.Session.PubSub do
  @moduledoc """
  Delivers session events to every subscribed client, independently of server restarts.

  Backed by Phoenix.PubSub under the name `Yach.PubSub` with one topic per
  session. Local subscribers are messaged directly from the broadcasting
  process, so events from one session server arrive in the order it sent them.
  """

  def child_spec(_opts), do: Phoenix.PubSub.child_spec(name: Yach.PubSub)

  @spec subscribe(String.t()) :: :ok
  def subscribe(id), do: Phoenix.PubSub.subscribe(Yach.PubSub, topic(id))

  @spec unsubscribe(String.t()) :: :ok
  def unsubscribe(id), do: Phoenix.PubSub.unsubscribe(Yach.PubSub, topic(id))

  @spec broadcast(String.t(), Yach.Event.t()) :: :ok
  def broadcast(id, %Yach.Event{} = event),
    do: Phoenix.PubSub.broadcast(Yach.PubSub, topic(id), event)

  defp topic(id), do: "session:" <> id
end
