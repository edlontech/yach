defmodule Yach.Application do
  @moduledoc "Starts the persistent headless runtime after applying migrations."
  use Application

  @impl true
  def start(_type, _args) do
    config = Application.fetch_env!(:yach, Yach.Repo)
    File.mkdir_p!(Path.dirname(Keyword.fetch!(config, :database)))

    {:ok, _, _} =
      Ecto.Migrator.with_repo(Yach.Repo, fn repo ->
        Ecto.Migrator.run(repo, :up, all: true)
      end)

    Supervisor.start_link(
      [
        Yach.Repo,
        {Task.Supervisor, name: Yach.Auth.Tasks},
        Yach.Auth.ChatGPT,
        Yach.Tool.Registry,
        Yach.Tools,
        Yach.Command.Registry,
        Yach.Commands,
        Yach.Session.Registry,
        Yach.Session.PubSub,
        Yach.Plugin.RuntimeSupervisor,
        Yach.MCP.Supervisor,
        Yach.Sessions
      ],
      strategy: :one_for_one,
      name: Yach.Supervisor
    )
  end
end
