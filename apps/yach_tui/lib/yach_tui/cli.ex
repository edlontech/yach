defmodule YachTui.CLI do
  @moduledoc """
  Command entry point for the terminal client.

  Starts the runtime, opens or resumes a session and runs the TUI until it
  exits. `mix yach` and the installed release both call `main/1`, so this
  module must not depend on Mix.
  """

  @placeholder_model "openai:gpt-5"

  @doc """
  Runs the client with the given command line arguments.
  """
  @spec main([String.t()]) :: no_return()
  def main(argv) do
    {opts, _rest} =
      OptionParser.parse!(argv,
        strict: [model: :string, resume: :string, cwd: :string, mode: :string]
      )

    {:ok, _apps} = Application.ensure_all_started(:yach_tui)

    id =
      with {:ok, id} <- open_session(opts) do
        id
      else
        {:error, error} -> fail("could not open the session: #{message(error)}")
      end

    YachTui.Logging.redirect_to_file!()

    {:ok, pid} = YachTui.App.start_link(session_id: id, login: not Yach.Models.any_configured?())
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    end

    System.stop(0)
    Process.sleep(:infinity)
  end

  @doc """
  Starts a session from `--model`, `--cwd` and `--mode`, or resumes the
  session given by `--resume`.

  A new session reuses the model, permission mode and reasoning effort of the
  most recently used session. `--model` and `--mode`, and `YACH_MODEL` and
  `YACH_MODE` for the two settings they cover, take precedence.
  """
  @spec open_session(keyword()) :: {:ok, String.t()} | {:error, term()}
  def open_session(opts) do
    with {:ok, mode} <- parse_mode(opts[:mode]),
         {:ok, model} <- model(opts[:resume], opts[:model]) do
      case opts[:resume] do
        nil ->
          Yach.Sessions.start(
            model: model,
            cwd: Path.expand(opts[:cwd] || File.cwd!()),
            mode: mode,
            effort: fresh_effort()
          )

        id ->
          with {:ok, ^id} <- Yach.Sessions.resume(id),
               :ok <- if(opts[:mode], do: Yach.Session.set_mode(id, mode), else: :ok),
               do: {:ok, id}
      end
    end
  end

  defp model(resume, _model) when is_binary(resume), do: {:ok, nil}
  defp model(nil, model) when is_binary(model), do: {:ok, model}

  defp model(nil, nil),
    do:
      {:ok,
       last_used(:model) || System.get_env("YACH_MODEL") || first_available() ||
         @placeholder_model}

  defp first_available, do: Yach.Models.available() |> List.first() |> then(&(&1 && &1.spec))

  # `--mode` wins, then YACH_MODE, then the mode the last session ran with.
  defp parse_mode(nil) do
    case Yach.Permissions.Mode.parse(System.get_env("YACH_MODE") || last_used(:permission_mode)) do
      {:ok, mode} -> {:ok, mode}
      :error -> {:ok, Yach.Permissions.Mode.default()}
    end
  end

  defp parse_mode(text) do
    case Yach.Permissions.Mode.parse(text) do
      {:ok, _} = ok -> ok
      :error -> {:error, "unknown mode #{text}; use ask, auto or yolo"}
    end
  end

  defp fresh_effort do
    text = last_used(:reasoning_effort)
    Enum.find(Yach.Session.reasoning_efforts(), &(Atom.to_string(&1) == text))
  end

  defp last_used(field) do
    case Yach.Sessions.list() do
      [session | _] -> Map.get(session, field)
      [] -> nil
    end
  end

  defp message(error) when is_exception(error), do: Exception.message(error)
  defp message(error), do: inspect(error)

  defp fail(message) do
    IO.puts(:stderr, message)
    exit({:shutdown, 1})
  end
end
