defmodule Yach.Session.PubSub do
  @moduledoc "Delivers session events to every subscribed client, independently of server restarts."

  def child_spec(_opts), do: Registry.child_spec(keys: :duplicate, name: __MODULE__)

  @spec subscribe(String.t()) :: :ok
  def subscribe(id) do
    {:ok, _} = Registry.register(__MODULE__, id, nil)
    :ok
  end

  @spec unsubscribe(String.t()) :: :ok
  def unsubscribe(id), do: Registry.unregister(__MODULE__, id)

  @spec broadcast(String.t(), Yach.Event.t()) :: :ok
  def broadcast(id, %Yach.Event{} = event) do
    Registry.dispatch(__MODULE__, id, fn entries ->
      for {pid, _} <- entries, do: send(pid, event)
    end)
  end
end
