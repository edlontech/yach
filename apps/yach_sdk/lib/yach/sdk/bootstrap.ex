defmodule Yach.SDK.Bootstrap do
  @moduledoc """
  The fixed entry point the host calls on a plugin node after starting it.

  Starts the plugin's OTP application, exports its manifest and keeps the
  callback table on this node so `Yach.SDK.Callback.run/3` can resolve ids
  without the host ever naming a plugin module.
  """

  alias Yach.SDK.Wire

  @callbacks_key {Yach.SDK, :callbacks}

  @doc "Starts `app` (an OTP application name as a string) and exports its manifest."
  @spec run(String.t()) :: {:ok, map()} | {:error, map()}
  def run(app) when is_binary(app) do
    with true <-
           app =~ ~r/\A[a-z][a-z0-9_]*\z/ ||
             {:error, error("unknown_app", "invalid application name")},
         # The name was checked above and this is the plugin's own node.
         atom = String.to_atom(app),
         :ok <- load(atom),
         {:ok, _started} <- start(atom),
         {:ok, module} <- manifest_module(atom),
         {:ok, wire, callbacks} <- export(module) do
      :persistent_term.put(@callbacks_key, callbacks)

      {:ok,
       %{
         "sdk_version" => Yach.SDK.version(),
         "wire_version" => Yach.SDK.wire_version(),
         "manifest" => wire
       }}
    end
  end

  @doc "The callback table stored by the last `run/1` on this node."
  @spec callbacks() :: %{String.t() => module()}
  def callbacks, do: :persistent_term.get(@callbacks_key, %{})

  defp load(app) do
    case Application.load(app) do
      :ok -> :ok
      {:error, {:already_loaded, ^app}} -> :ok
      {:error, _} -> {:error, error("unknown_app", "no application named #{app} on this node")}
    end
  end

  defp start(app) do
    case Application.ensure_all_started(app) do
      {:ok, started} -> {:ok, started}
      {:error, reason} -> {:error, error("start_failed", inspect(reason))}
    end
  end

  defp manifest_module(app) do
    case Application.get_env(app, :yach_plugin) do
      module when is_atom(module) and not is_nil(module) ->
        if Code.ensure_loaded?(module) and function_exported?(module, :manifest, 0),
          do: {:ok, module},
          else: {:error, error("no_manifest_module", "#{inspect(module)} has no manifest/0")}

      _ ->
        {:error, error("no_manifest_module", "#{app} sets no :yach_plugin env")}
    end
  end

  defp export(module) do
    case Wire.export_manifest(module) do
      {:ok, _, _} = ok -> ok
      {:error, errors} -> {:error, error("invalid_manifest", Enum.join(errors, "; "))}
    end
  end

  defp error(code, message), do: %{"code" => code, "message" => message}
end
