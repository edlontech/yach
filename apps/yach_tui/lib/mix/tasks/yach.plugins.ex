defmodule Mix.Tasks.Yach.Plugins do
  @shortdoc "Installs, updates or lists Yach plugins"
  @moduledoc """
  Builds and inspects the plugins declared in `~/.yach/plugins.exs` and, once
  trusted, in the project's `.yach/plugins.exs`.

      mix yach.plugins install
      mix yach.plugins update my_plugin
      mix yach.plugins list --cwd ../other-project

  `install` builds every declared plugin that is not installed yet, streaming
  Mix output. `update ID` rebuilds one plugin against fresh dependencies.
  `list` prints each plugin's scope and status. An untrusted project config is
  only evaluated after you confirm on the terminal.

  Starting the application also boots any installed global plugins.
  """
  use Mix.Task

  @impl true
  def run(args) do
    Mix.Task.run("app.start")

    case YachTui.PluginCLI.main(args) do
      :ok ->
        :ok

      {:error, message} ->
        Mix.shell().error(message)
        exit({:shutdown, 1})
    end
  end
end
