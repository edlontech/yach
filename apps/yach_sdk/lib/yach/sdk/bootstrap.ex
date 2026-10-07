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
         {:ok, app_atom} <- find_app(app),
         {:ok, _started} <- start(app_atom),
         {:ok, module} <- manifest_module(app_atom),
         {:ok, wire, callbacks} <- export(module) do
      :persistent_term.put(@callbacks_key, callbacks)

      {:ok,
       %{
         "sdk_version" => Yach.SDK.version(),
         "wire_version" => Yach.SDK.wire_version(),
         "otp_release" => System.otp_release(),
         "elixir_version" => System.version(),
         "manifest" => wire
       }}
    end
  end

  @doc "The callback table stored by the last `run/1` on this node."
  @spec callbacks() :: %{String.t() => mfa()}
  def callbacks, do: :persistent_term.get(@callbacks_key, %{})

  defp find_app(app) do
    loaded = Application.loaded_applications() |> Enum.map(&elem(&1, 0))

    case Enum.find(loaded, &(Atom.to_string(&1) == app)) || code_path_app(app) do
      nil -> {:error, error("unknown_app", "no application named #{app} on this node")}
      atom -> {:ok, atom}
    end
  end

  defp code_path_app(app) do
    files = Enum.map(:code.get_path(), &Path.join(to_string(&1), app <> ".app"))

    with file when is_binary(file) <- Enum.find(files, &File.regular?/1),
         {:ok, [{:application, atom, _}]} <- :file.consult(String.to_charlist(file)),
         true <- Atom.to_string(atom) == app do
      Application.load(atom)
      atom
    else
      _ -> nil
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
