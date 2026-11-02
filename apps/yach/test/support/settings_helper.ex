defmodule Yach.SettingsHelper do
  @moduledoc """
  Writes settings for one test and restores the previous file afterwards.
  Tests using it must not be async: the file and its cache are global.
  """
  import ExUnit.Callbacks, only: [on_exit: 1]

  @doc "Sets each `{key, text}` pair with `Yach.Settings.set/2`."
  @spec put_settings([{String.t(), String.t()}]) :: :ok
  def put_settings(pairs) do
    path = Yach.Settings.path()
    previous = File.read(path)

    on_exit(fn ->
      case previous do
        {:ok, text} -> File.write!(path, text)
        {:error, _} -> File.rm(path)
      end

      Yach.Settings.load()
    end)

    Enum.each(pairs, fn {key, text} -> :ok = Yach.Settings.set(key, text) end)
  end
end
