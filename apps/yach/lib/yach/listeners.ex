defmodule Yach.Listeners do
  @moduledoc """
  Fire-and-forget dispatch of session event notifications to plugin listeners.

  Each matching listener runs in its own task under the session's task
  supervisor, unlinked from the caller, through `Yach.Plugin.Call.listener/6`
  with the listener's own timeout. Nothing waits for the result: a failure is
  logged and dropped, and there is no ordering between notifications.
  """

  require Logger

  alias Yach.Plugin.Call

  @doc "Starts one unlinked task per listener of `event` under `tasks`; returns immediately."
  @spec notify([Yach.Plugins.listener_ref()], String.t(), map(), map(), pid()) :: :ok
  def notify(listeners, event, payload, context, tasks) do
    for %{event: ^event} = ref <- listeners do
      Task.Supervisor.start_child(tasks, fn -> run_listener(ref, event, payload, context) end)
    end

    :ok
  end

  defp run_listener(ref, event, payload, context) do
    context = Map.put(context, :source, ref.plugin_id)
    id = "listener:" <> ref.listener_id

    with {:error, error} <- Call.listener(ref.node, id, event, payload, context, ref.timeout) do
      Logger.warning(
        "listener #{ref.plugin_id}/#{ref.listener_id} failed on #{event}: " <>
          Exception.message(error)
      )
    end
  end

  @doc "The listeners in `new` not in `old`, compared by plugin, listener and node."
  @spec added([Yach.Plugins.listener_ref()], [Yach.Plugins.listener_ref()]) ::
          [Yach.Plugins.listener_ref()]
  def added(old, new) do
    seen = MapSet.new(old, &identity/1)
    Enum.reject(new, &MapSet.member?(seen, identity(&1)))
  end

  defp identity(ref), do: {ref.plugin_id, ref.listener_id, ref.node}
end
