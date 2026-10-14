defmodule YachTui.Browser do
  @moduledoc """
  Opens a URL in the default browser with `open` on macOS and `xdg-open`
  elsewhere.
  """

  @doc """
  Starts opening `url` in a separate, unlinked process and returns at once.

  The opener can run in the foreground (`xdg-open` over SSH or with a cold
  browser), so the caller never waits for it. A missing opener or a non-zero
  exit is ignored: the caller prints the URL for the user to open by hand.
  """
  @spec open(String.t()) :: :ok
  def open(url) when is_binary(url) do
    spawn(fn -> run_opener(url) end)
    :ok
  end

  defp run_opener(url) do
    System.cmd(opener(), [url], stderr_to_stdout: true)
  rescue
    _error -> :error
  end

  defp opener, do: if(:os.type() == {:unix, :darwin}, do: "open", else: "xdg-open")
end
