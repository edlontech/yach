defmodule Mix.Tasks.Yach.Auth do
  @shortdoc "Signs in to or out of a ChatGPT subscription"
  @moduledoc """
  Manages the ChatGPT subscription sign-in, before or between sessions.

      mix yach.auth login
      mix yach.auth status
      mix yach.auth logout

  `login` prints the sign-in URL and opens it in the browser. When the browser
  cannot reach this machine, paste the address it was redirected to. `status`
  shows the signed-in account, whether plan usage was granted, and when the
  token expires. `logout` removes the stored session.
  """
  use Mix.Task

  @impl true
  def run(args) do
    Mix.Task.run("app.start")

    case YachTui.AuthCLI.main(args) do
      :ok ->
        :ok

      {:error, message} ->
        Mix.shell().error(message)
        exit({:shutdown, 1})
    end
  end
end
