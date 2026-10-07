defmodule Mix.Tasks.Yach do
  @shortdoc "Starts or resumes a session and opens the Yach TUI"
  @moduledoc """
  Starts a session (or resumes one) and opens the terminal client.

      mix yach --model anthropic:claude-haiku-4-5-20251001
      mix yach --resume SESSION_ID
      mix yach --model openai:gpt-4o-mini --cwd ../other-project

  Options:

    * `--model` - model for a new session; defaults to the `YACH_MODEL`
      environment variable. Required unless `--resume` is given.
    * `--resume` - id of a saved session to resume.
    * `--cwd` - working directory for a new session; defaults to the
      current directory.

  Run it from the umbrella root. Logs go to `~/.yach/logs/tui.log` while the
  TUI runs. `/quit` or Ctrl-C restores the terminal and stops the VM.
  """
  use Mix.Task

  @impl true
  def run(args) do
    {opts, _rest} =
      OptionParser.parse!(args, strict: [model: :string, resume: :string, cwd: :string])

    model = opts[:model] || System.get_env("YACH_MODEL")

    if is_nil(opts[:resume]) and is_nil(model),
      do: fail("a model is required: pass --model or set YACH_MODEL")

    Mix.Task.run("app.start")
    YachTui.Logging.redirect_to_file!()

    id =
      case session(opts[:resume], model, opts[:cwd]) do
        {:ok, id} -> id
        {:error, error} -> fail("could not open the session: #{message(error)}")
      end

    {:ok, pid} = YachTui.App.start_link(session_id: id)
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    end

    System.stop(0)
    Process.sleep(:infinity)
  end

  defp session(nil, model, cwd),
    do: Yach.Sessions.start(model: model, cwd: Path.expand(cwd || File.cwd!()))

  defp session(id, _model, _cwd), do: Yach.Sessions.resume(id)

  defp message(error) when is_exception(error), do: Exception.message(error)
  defp message(error), do: inspect(error)

  defp fail(message) do
    Mix.shell().error(message)
    exit({:shutdown, 1})
  end
end
