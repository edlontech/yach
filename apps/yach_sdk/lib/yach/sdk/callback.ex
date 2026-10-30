defmodule Yach.SDK.Callback do
  @moduledoc """
  Runs one callback by id on the plugin node and returns a wire result.

  The host starts this under `Yach.SDK.Tasks` with `Task.Supervisor.async/4`
  and owns the deadline; the link kills this task when the host action dies.
  """

  alias Yach.SDK.Bootstrap
  alias Yach.SDK.Wire

  @doc """
  Runs the callback registered under `id` and returns a wire-encoded result.

  An unknown id, a raised error or a thrown value becomes an error map rather
  than an exception, so the host always receives a call result.
  """
  @spec run(String.t(), map(), map()) :: map()
  def run(id, payload, context) do
    case Map.fetch(Bootstrap.callbacks(), id) do
      {:ok, mod} ->
        try do
          Wire.encode_result(apply(mod, :call, args(id, payload, context)))
        rescue
          error -> %{"error" => Wire.encode_error(error)}
        catch
          kind, reason -> %{"error" => Wire.encode_error({kind, reason})}
        end

      :error ->
        %{"error" => %{"code" => "unknown_callback", "message" => "no callback #{id}"}}
    end
  end

  defp args("tool:" <> _, payload, context), do: [payload["arguments"], context]
  defp args("command:" <> _, payload, context), do: [payload["args"], context]
  defp args("hook:" <> _, payload, context), do: [payload["event"], payload["payload"], context]

  defp args("listener:" <> _, payload, context),
    do: [payload["event"], payload["payload"], context]
end
