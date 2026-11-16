defmodule Yach.Plugin.Settings do
  @moduledoc """
  Turns the `settings` of a plugin's wire manifest into `Yach.Settings`
  schema rows, keyed `plugins.<id>.<key>`.

  The SDK checks the shape of each setting on the plugin node; whether the
  type is one this host knows and the default is a value of it is decided
  here, when the plugin is installed.
  """

  @types ~w(boolean pos_integer non_neg_integer fraction duration duration_or_zero model string secret)

  @doc "The schema rows of plugin `id`, or the first setting that is not valid."
  @spec schema(String.t(), map()) :: {:ok, [Yach.Settings.schema_row()]} | {:error, String.t()}
  def schema(id, manifest) do
    # An install made before settings existed has no such key; it must not
    # crash the catalog while it waits for `yach plugins update`.
    settings = manifest["settings"] || []

    Enum.reduce_while(settings, {:ok, []}, fn setting, {:ok, rows} ->
      with {:ok, type} <- type(setting["type"]),
           {:ok, default} <- default(type, setting["default"]) do
        row = {"plugins.#{id}.#{setting["key"]}", type, default, setting["doc"]}
        {:cont, {:ok, rows ++ [row]}}
      else
        {:error, message} -> {:halt, {:error, "setting #{setting["key"]}: #{message}"}}
      end
    end)
  end

  # The names were checked against the list above.
  defp type(name) when name in @types, do: {:ok, String.to_atom(name)}
  defp type(%{"enum" => values}), do: {:ok, {:enum, values}}
  defp type(other), do: {:error, "unknown type #{inspect(other)}"}

  defp default(_type, nil), do: {:ok, nil}
  defp default(type, value), do: Yach.Settings.cast(type, value)
end
