defmodule YachTui.CLI do
  @moduledoc """
  Command entry point for the terminal client.

  Starts the runtime, opens or resumes a session and runs the TUI until it
  exits. `yach plugins ...` runs `YachTui.PluginCLI` instead of opening the
  TUI. `mix yach` and the installed release both call `main/1`, so this
  module must not depend on Mix.
  """

  alias Yach.Permissions.Mode

  @doc """
  Runs the client with the given command line arguments.
  """
  @spec main([String.t()]) :: no_return()
  def main(["plugins" | argv]) do
    # Only the command's own output belongs on the terminal.
    YachTui.Logging.redirect_to_file!()
    {:ok, _apps} = Application.ensure_all_started(:yach_tui)

    case YachTui.PluginCLI.main(argv) do
      :ok ->
        System.halt(0)

      {:error, message} ->
        IO.puts(:stderr, message)
        System.halt(1)
    end
  end

  def main(argv) do
    {opts, _rest} =
      OptionParser.parse!(argv,
        strict: [
          model: :string,
          resume: :string,
          continue: :boolean,
          cwd: :string,
          mode: :string
        ]
      )

    {:ok, _apps} = Application.ensure_all_started(:yach_tui)

    id =
      case open_session(opts) do
        {:ok, id} -> id
        {:error, error} -> fail("could not open the session: #{message(error)}")
      end

    YachTui.Logging.redirect_to_file!()

    {:ok, pid} =
      YachTui.App.start_link(
        session_id: id,
        login: not Yach.Models.any_configured?(),
        mouse_capture: Yach.Settings.get("tui.mouse_capture")
      )

    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    end

    stop(0)
  end

  defp stop(status) do
    System.stop(status)
    Process.sleep(:infinity)
  end

  @doc """
  Starts a session from `--model`, `--cwd` and `--mode`, resumes the
  session given by `--resume`, or with `--continue` resumes the most recently
  updated session started in `--cwd` (default: the current directory).

  A new session takes `--model` and `--mode` when given; `Yach.Sessions.start/1`
  resolves the rest from the `defaults.*` settings, then the most recently used
  session.
  """
  @spec open_session(keyword()) :: {:ok, String.t()} | {:error, term()}
  def open_session(opts) do
    with {:ok, mode} <- parse_mode(opts[:mode]) do
      case {opts[:resume], opts[:continue]} do
        {nil, true} -> continue_session(cwd(opts), mode)
        {nil, _} -> Yach.Sessions.start(new_session(opts, mode))
        {_id, true} -> {:error, "use either --resume or --continue"}
        {id, _} -> resume_session(id, mode)
      end
    end
  end

  defp cwd(opts), do: Path.expand(opts[:cwd] || File.cwd!())

  defp continue_session(cwd, mode) do
    case Yach.Sessions.list(cwd: cwd) do
      [%{id: id} | _] -> resume_session(id, mode)
      [] -> {:error, "no saved session in #{cwd}"}
    end
  end

  # Options left out are resolved by `Yach.Sessions.start/1`.
  defp new_session(opts, mode) do
    [cwd: cwd(opts)] ++
      if(opts[:model], do: [model: opts[:model]], else: []) ++
      if mode, do: [mode: mode], else: []
  end

  defp resume_session(id, mode) do
    with {:ok, ^id} <- Yach.Sessions.resume(id),
         :ok <- if(mode, do: Yach.Session.set_mode(id, mode), else: :ok),
         do: {:ok, id}
  end

  defp parse_mode(nil), do: {:ok, nil}

  defp parse_mode(text) do
    case Mode.parse(text) do
      {:ok, _} = ok -> ok
      :error -> {:error, "unknown mode #{text}; use ask, auto or yolo"}
    end
  end

  defp message(error) when is_exception(error), do: Exception.message(error)
  defp message(error) when is_binary(error), do: error
  defp message(error), do: inspect(error)

  defp fail(message) do
    IO.puts(:stderr, message)
    exit({:shutdown, 1})
  end
end
