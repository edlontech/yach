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
    * `--mode` - permission mode: ask, auto or yolo. New sessions default to
      `YACH_MODE`, then ask; resumed sessions keep their mode unless overridden.
    * `--cwd` - working directory for a new session; defaults to the
      current directory.

  Sign in to ChatGPT or store a provider API key with `/login`. When no
  provider has credentials yet, the TUI opens the `/login` picker on launch
  and a new session starts on a placeholder model, replaced by the first
  model of the provider you sign in to.

  Run it from the umbrella root. Logs go to `~/.yach/logs/tui.log` while the
  TUI runs. `/quit` or Ctrl-C restores the terminal and stops the VM.
  """
  use Mix.Task

  @placeholder_model "openai:gpt-5"

  @impl true
  def run(args) do
    {opts, _rest} =
      OptionParser.parse!(args,
        strict: [model: :string, resume: :string, cwd: :string, mode: :string]
      )

    Mix.Task.run("app.start")

    id =
      with {:ok, id} <- open_session(opts) do
        id
      else
        {:error, error} -> fail("could not open the session: #{message(error)}")
      end

    YachTui.Logging.redirect_to_file!()

    {:ok, pid} = YachTui.App.start_link(session_id: id, login: Yach.Models.available() == [])
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    end

    System.stop(0)
    Process.sleep(:infinity)
  end

  defp model(resume, _model) when is_binary(resume), do: {:ok, nil}
  defp model(nil, model) when is_binary(model), do: {:ok, model}

  defp model(nil, nil),
    do:
      {:ok,
       last_used() || System.get_env("YACH_MODEL") || first_available() || @placeholder_model}

  defp last_used, do: Yach.Sessions.list() |> List.first() |> then(&(&1 && &1.model))
  defp first_available, do: Yach.Models.available() |> List.first() |> then(&(&1 && &1.spec))

  @doc false
  def open_session(opts) do
    with {:ok, mode} <- parse_mode(opts[:mode]),
         {:ok, model} <- model(opts[:resume], opts[:model]) do
      case opts[:resume] do
        nil ->
          Yach.Sessions.start(
            model: model,
            cwd: Path.expand(opts[:cwd] || File.cwd!()),
            mode: mode
          )

        id ->
          with {:ok, ^id} <- Yach.Sessions.resume(id),
               :ok <- if(opts[:mode], do: Yach.Session.set_mode(id, mode), else: :ok),
               do: {:ok, id}
      end
    end
  end

  defp parse_mode(nil), do: {:ok, Yach.Permissions.Mode.default()}

  defp parse_mode(text) do
    case Yach.Permissions.Mode.parse(text) do
      {:ok, _} = ok -> ok
      :error -> {:error, "unknown mode #{text}; use ask, auto or yolo"}
    end
  end

  defp message(error) when is_exception(error), do: Exception.message(error)
  defp message(error), do: inspect(error)

  defp fail(message) do
    Mix.shell().error(message)
    exit({:shutdown, 1})
  end
end
