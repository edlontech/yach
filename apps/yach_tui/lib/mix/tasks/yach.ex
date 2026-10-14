defmodule Mix.Tasks.Yach do
  @shortdoc "Starts or resumes a session and opens the Yach TUI"
  @moduledoc """
  Starts a session (or resumes one) and opens the terminal client.

      mix yach
      mix yach --model anthropic:claude-haiku-4-5-20251001
      mix yach --resume SESSION_ID
      mix yach --model openai:gpt-4o-mini --cwd ../other-project

  Options:

    * `--model` - model for a new session. Defaults to the model of the most
      recently used session, then `YACH_MODEL`, then the first model in
      `Yach.Models.available/0`. Change it later with `/models`.
    * `--resume` - id of a saved session to resume, with its own model.
    * `--cwd` - working directory for a new session; defaults to the
      current directory.

  To use a ChatGPT subscription instead of an API key, sign in first with
  `mix yach.auth login`.

  Run it from the umbrella root. Logs go to `~/.yach/logs/tui.log` while the
  TUI runs. `/quit` or Ctrl-C restores the terminal and stops the VM.
  """
  use Mix.Task

  @impl true
  def run(args) do
    {opts, _rest} =
      OptionParser.parse!(args, strict: [model: :string, resume: :string, cwd: :string])

    Mix.Task.run("app.start")

    id =
      with {:ok, model} <- model(opts[:resume], opts[:model]),
           {:ok, id} <- session(opts[:resume], model, opts[:cwd]) do
        id
      else
        {:error, error} -> fail("could not open the session: #{message(error)}")
      end

    YachTui.Logging.redirect_to_file!()

    {:ok, pid} = YachTui.App.start_link(session_id: id)
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    end

    System.stop(0)
    Process.sleep(:infinity)
  end

  defp model(resume, _model) when is_binary(resume), do: {:ok, nil}
  defp model(nil, model) when is_binary(model), do: {:ok, model}

  defp model(nil, nil) do
    case last_used() || System.get_env("YACH_MODEL") || first_available() do
      nil ->
        {:error,
         "no model: pass --model, configure a provider API key, or run mix yach.auth login"}

      model ->
        {:ok, model}
    end
  end

  defp last_used, do: Yach.Sessions.list() |> List.first() |> then(&(&1 && &1.model))
  defp first_available, do: Yach.Models.available() |> List.first() |> then(&(&1 && &1.spec))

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
