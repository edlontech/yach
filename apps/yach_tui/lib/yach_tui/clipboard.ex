defmodule YachTui.Clipboard do
  @moduledoc """
  Copies text to the system clipboard: `pbcopy` on macOS, `wl-copy` under
  Wayland, `xclip` or `xsel` under X11. Without one of those, as over SSH, it
  writes an OSC 52 escape to `/dev/tty`, which most terminals turn into a
  clipboard write.
  """

  @doc """
  Starts copying `text` in a separate, unlinked process and returns at once,
  so a failing tool can never take the client down. Failures are ignored.
  """
  @spec copy(String.t()) :: :ok
  def copy(text) when is_binary(text) do
    spawn(fn -> write(tool(), text) end)
    :ok
  end

  defp write({path, args}, text) do
    port = Port.open({:spawn_executable, path}, [:binary, args: args])
    Port.command(port, text)
    Port.close(port)
  end

  # Written to `/dev/tty` so it never interleaves with the frames the runtime
  # writes to stdout.
  defp write(nil, text) do
    with {:ok, tty} <- File.open("/dev/tty", [:write]) do
      IO.binwrite(tty, "\e]52;c;#{Base.encode64(text)}\a")
      File.close(tty)
    end
  end

  defp tool do
    cond do
      :os.type() == {:unix, :darwin} ->
        find("pbcopy", [])

      System.get_env("WAYLAND_DISPLAY") ->
        find("wl-copy", [])

      System.get_env("DISPLAY") ->
        find("xclip", ["-selection", "clipboard"]) || find("xsel", ["--clipboard", "--input"])

      true ->
        nil
    end
  end

  defp find(name, args) do
    if path = System.find_executable(name), do: {path, args}
  end
end
