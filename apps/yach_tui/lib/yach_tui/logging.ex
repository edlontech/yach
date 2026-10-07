defmodule YachTui.Logging do
  @moduledoc "Keeps Logger output off the terminal while the TUI owns it."

  @doc """
  Replaces the console log handler with a file handler writing to
  `~/.yach/logs/tui.log`. Raises if the file handler cannot be installed.
  """
  @spec redirect_to_file!() :: :ok
  def redirect_to_file! do
    path = Path.expand("~/.yach/logs/tui.log")
    File.mkdir_p!(Path.dirname(path))
    _ = :logger.remove_handler(:default)

    case :logger.add_handler(:yach_file, :logger_std_h, %{
           config: %{file: String.to_charlist(path)}
         }) do
      :ok -> :ok
      {:error, {:already_exist, :yach_file}} -> :ok
      {:error, reason} -> raise "could not redirect logs to #{path}: #{inspect(reason)}"
    end
  end
end
