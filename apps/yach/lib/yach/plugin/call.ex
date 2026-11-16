defmodule Yach.Plugin.Call do
  @moduledoc """
  Runs one plugin callback on its peer node with a host-owned deadline.

  The callback runs as a task under the peer's `Yach.SDK.Tasks`, started with
  `Task.Supervisor.async/4` so it is linked to the calling host process:
  cancelling or killing the host action kills the remote work, and
  `Task.yield/2` plus `Task.shutdown/2` resolve the result-or-deadline race to
  exactly one outcome. Registry entries dispatch here with
  `{Yach.Plugin.Call, :tool | :command, [node, callback_id, plugin_id]}`; hooks
  and listeners are called directly by `Yach.Hooks` and `Yach.Listeners`. The
  plugin id becomes the context's `:source`, so `Yach.UI` calls made by the
  callback are attributed to (and cleared with) that plugin. `:ui_server` and
  `:handle` cross too, so a plugin running for a team member asks the user
  through the root session like built-in tools do. `:deadline_ms` does not:
  it is this node's monotonic time and means nothing on the peer. Every call
  adds `:settings`, the current values of the plugin's own settings, secrets
  included, so a change applies on the next call.
  """

  alias Yach.Error.Plugin.CallbackFailed
  alias Yach.Error.Plugin.CallbackTimeout
  alias Yach.SDK.Wire

  @context_keys [:session_id, :cwd, :tool_call_id, :server, :ui_server, :handle, :model, :source]

  @doc "Runs a tool callback; the caller's watchdog bounds it."
  @spec tool(node(), String.t(), String.t(), map(), map()) ::
          {:ok, String.t()} | {:ok, String.t(), [Yach.Tool.image()]} | {:error, Exception.t()}
  def tool(node, id, source, arguments, context) do
    context = Map.put(context, :source, source)

    case invoke(node, id, %{"arguments" => arguments}, context, :infinity) do
      {:ok, text} when is_binary(text) -> {:ok, text}
      {:ok, _text, _images} = shown -> shown
      {:error, _} = error -> error
      other -> {:error, failed(id, "bad_return", inspect(other))}
    end
  end

  @doc "Runs a command callback; the caller's command timeout bounds it."
  @spec command(node(), String.t(), String.t(), String.t(), map()) ::
          :ok | {:error, Exception.t()}
  def command(node, id, source, args, context) do
    case invoke(node, id, %{"args" => args}, Map.put(context, :source, source), :infinity) do
      :ok -> :ok
      {:error, _} = error -> error
      other -> {:error, failed(id, "bad_return", inspect(other))}
    end
  end

  @doc "Runs a hook callback under its declared timeout."
  @spec hook(node(), String.t(), String.t(), map(), map(), timeout()) ::
          :ok | {:continue, map()} | {:deny, String.t()} | {:error, Exception.t()}
  def hook(node, id, event, payload, context, timeout) do
    case invoke(node, id, %{"event" => event, "payload" => payload}, context, timeout) do
      result when result == :ok or elem(result, 0) in [:continue, :deny, :error] -> result
      other -> {:error, failed(id, "bad_return", inspect(other))}
    end
  end

  @doc "Runs a listener callback under its declared timeout; any non-error result is `:ok`."
  @spec listener(node(), String.t(), String.t(), map(), map(), timeout()) ::
          :ok | {:error, Exception.t()}
  def listener(node, id, event, payload, context, timeout) do
    case invoke(node, id, %{"event" => event, "payload" => payload}, context, timeout) do
      {:error, _} = error -> error
      _other -> :ok
    end
  end

  defp invoke(node, id, payload, context, timeout) do
    metadata = %{event: :call, callback_id: id, node: node}

    context =
      context
      |> Map.take(@context_keys)
      |> Map.put(:settings, Yach.Settings.under("plugins.#{context[:source]}."))

    :telemetry.span([:yach, :plugin], metadata, fn ->
      {run(node, id, payload, context, timeout), metadata}
    end)
  end

  defp run(node, id, payload, context, timeout) do
    task =
      Task.Supervisor.async({Yach.SDK.Tasks, node}, Yach.SDK.Callback, :run, [
        id,
        payload,
        context
      ])

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, wire} -> decode(id, wire)
      {:exit, reason} -> {:error, failed(id, "exit", inspect(reason))}
      nil -> {:error, %CallbackTimeout{callback_id: id, timeout: timeout}}
    end
  catch
    # NOTE: the peer is gone; its owner will report node_down shortly.
    :exit, reason -> {:error, failed(id, "noconnection", inspect(reason))}
  end

  defp decode(id, wire) do
    case Wire.decode_result(wire) do
      {:error, %{code: code, message: message}} -> {:error, failed(id, code, message)}
      result -> result
    end
  end

  defp failed(id, code, message),
    do: %CallbackFailed{callback_id: id, code: code, message: message}
end
