defmodule YachTui.Alert do
  @moduledoc """
  Draws the user's attention to a prompt while another tab or window is
  focused: a terminal bell plus an OS notification (`osascript` on macOS,
  `notify-send` elsewhere).
  """

  @max_body 140

  @doc """
  Rings the terminal bell through `/dev/tty` and starts an OS notification
  in a separate, unlinked process. Failures are ignored: the prompt is still
  shown in the client.
  """
  @spec send(String.t(), String.t()) :: :ok
  def send(title, body) when is_binary(title) and is_binary(body) do
    ring_bell()
    spawn(fn -> notify(title, truncate(body)) end)
    :ok
  end

  # The bell goes to `/dev/tty` so it never interleaves with the frames the
  # runtime writes to stdout.
  defp ring_bell do
    case File.open("/dev/tty", [:write]) do
      {:ok, tty} ->
        IO.binwrite(tty, "\a")
        File.close(tty)

      _error ->
        :ok
    end
  end

  defp notify(title, body) do
    case :os.type() do
      {:unix, :darwin} ->
        System.cmd("osascript", ["-e", script(title, body)], stderr_to_stdout: true)

      {:unix, _} ->
        System.cmd("notify-send", [title, body], stderr_to_stdout: true)

      _ ->
        :ok
    end
  rescue
    _error -> :error
  end

  defp script(title, body) do
    ~s(display notification #{apple_string(body)} with title #{apple_string(title)})
  end

  defp apple_string(text) do
    text
    |> String.replace("\\", "\\\\")
    |> String.replace("\"", "\\\"")
    |> then(&~s("#{&1}"))
  end

  defp truncate(text) do
    if String.length(text) <= @max_body, do: text, else: String.slice(text, 0, @max_body) <> "…"
  end
end
