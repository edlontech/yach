defmodule Mix.Tasks.Yach do
  @shortdoc "Starts or resumes a session and opens the Yach TUI"
  @moduledoc """
  Starts a session (or resumes one) and opens the terminal client.

      mix yach
      mix yach --model anthropic:claude-haiku-4-5-20251001
      mix yach --resume SESSION_ID
      mix yach --continue
      mix yach --model openai:gpt-4o-mini --cwd ../other-project
      mix yach plugins install

  `mix yach plugins install | update ID | list` builds and lists plugins
  instead of opening the TUI; see `YachTui.PluginCLI`.

  Options:

    * `--model` - model for a new session. Defaults to the `defaults.model`
      setting, then the model of the most recently used session, then the
      first model in `Yach.Models.available/0`. Change it later with `/models`.
    * `--resume` - id of a saved session to resume, with its own model.
    * `--continue` - resumes the most recently used session started in
      `--cwd` (default: the current directory). Fails when there is none.
    * `--mode` - permission mode: ask, auto or yolo. New sessions default to
      the `defaults.mode` setting, then the mode of the most recently used
      session, then ask;
      resumed sessions keep their mode unless overridden.
    * `--cwd` - working directory for a new session; defaults to the
      current directory.

  Sign in to ChatGPT or a Claude Pro/Max plan, or store a provider API key,
  with `/login`. When no
  provider has credentials yet, the TUI opens the `/login` picker on launch
  and a new session starts on a placeholder model, replaced by the first
  model of the provider you sign in to.

  A new session takes its reasoning effort from the `defaults.effort` setting,
  then the most recently used session. See `/settings`.

  This task is a thin wrapper around `YachTui.CLI.main/1`, which the installed
  release also calls. Logs go to `~/.yach/logs/tui.log` while the TUI runs.
  `/quit` or Ctrl-C restores the terminal and stops the VM.
  """
  use Mix.Task

  @impl true
  def run(args), do: YachTui.CLI.main(args)

  defdelegate open_session(opts), to: YachTui.CLI
end
