defmodule YachTui.Editor do
  @moduledoc """
  Edits text in the user's editor: `$VISUAL`, else `$EDITOR`, else `vi`.

  The editor needs the terminal the TUI is drawn on, but Erlang starts port
  programs in a new session with no controlling terminal, so `/dev/tty` is
  unavailable to them. A small shell script opens the BEAM's terminal device
  by path (from `ps`) instead. It saves the terminal mode, leaves the
  alternate screen and turns off bracketed paste and mouse reporting, runs
  the editor, then puts all of it back. The caller must not draw or read
  input until `edit/2` returns, and must redraw the whole frame after it.

  The editor runs outside the terminal's session, so it is not told about
  resizes while it is open.
  """

  @script ~S"""
  tty=$1 file=$2 mouse=$3
  saved=$(stty -g <"$tty") || exit 125
  printf '\033[?2004l\033[?1000l\033[?1002l\033[?1003l\033[?1015l\033[?1006l\033[?1049l\033[?25h' >"$tty"
  stty sane -isig <"$tty"
  eval "$YACH_EDITOR \"\$file\"" <"$tty" >"$tty" 2>&1
  status=$?
  stty "$saved" <"$tty"
  printf '\033[?1049h\033[?2004h' >"$tty"
  if [ "$mouse" = true ]; then
    printf '\033[?1000h\033[?1002h\033[?1003h\033[?1015h\033[?1006h' >"$tty"
  fi
  exit $status
  """

  @doc """
  Opens `text` in the editor and returns the saved text without trailing
  whitespace. `mouse_capture?` re-enables mouse reporting afterwards.

  Blocks until the editor exits. A non-zero exit, such as Vim's `:cq`,
  returns `{:error, {:exit, status}}` so the caller keeps its text.
  """
  @spec edit(String.t(), boolean()) ::
          {:ok, String.t()} | {:error, :no_terminal | {:exit, pos_integer()}}
  def edit(text, mouse_capture?) do
    with {:ok, tty} <- terminal() do
      path = Path.join(System.tmp_dir!(), "yach-prompt-#{System.unique_integer([:positive])}.md")
      File.write!(path, text)

      try do
        run(tty, path, mouse_capture?)
      after
        File.rm(path)
      end
    end
  end

  defp run(tty, path, mouse_capture?) do
    case System.cmd("sh", ["-c", @script, "sh", tty, path, to_string(mouse_capture?)],
           env: [{"YACH_EDITOR", command()}],
           stderr_to_stdout: true
         ) do
      {_output, 0} -> {:ok, path |> File.read!() |> String.trim_trailing()}
      {_output, status} -> {:error, {:exit, status}}
    end
  end

  defp command,
    do:
      Enum.find(
        [System.get_env("VISUAL"), System.get_env("EDITOR")],
        "vi",
        &(&1 not in [nil, ""])
      )

  # `ps` prints `?` (Linux) or `??` (macOS) when there is no terminal.
  defp terminal do
    case System.cmd("ps", ["-o", "tty=", "-p", System.pid()], stderr_to_stdout: true) do
      {name, 0} ->
        case String.trim(name) do
          "?" <> _ -> {:error, :no_terminal}
          "" -> {:error, :no_terminal}
          name -> {:ok, "/dev/" <> name}
        end

      _error ->
        {:error, :no_terminal}
    end
  end
end
