defmodule Yach.Application do
  @moduledoc """
  Starts the persistent headless runtime after applying migrations and loading
  API keys stored in the OS keychain (`Yach.Auth.ApiKey.load/0`).
  """
  use Application

  @impl true
  def start(_type, _args) do
    config = Application.fetch_env!(:yach, Yach.Repo)
    File.mkdir_p!(Path.dirname(Keyword.fetch!(config, :database)))

    {:ok, _, _} =
      Ecto.Migrator.with_repo(Yach.Repo, fn repo ->
        Ecto.Migrator.run(repo, :up, all: true)
      end)

    if Application.get_env(:yach, :load_api_keys, true), do: Yach.Auth.ApiKey.load()

    Supervisor.start_link(
      [
        Yach.Repo,
        Yach.Permissions.Policies,
        {Task.Supervisor, name: Yach.Auth.Tasks},
        Yach.Auth.ChatGPT,
        Yach.MCP.OAuth,
        Yach.Tool.Registry,
        Yach.Tools,
        Yach.Command.Registry,
        Yach.Commands,
        Yach.Session.Registry,
        Yach.Session.PubSub,
        Yach.Plugin.RuntimeSupervisor,
        Yach.MCP.Supervisor,
        Yach.Sessions
      ] ++ dev_children(),
      strategy: :one_for_one,
      name: Yach.Supervisor
    )
  end

  if Mix.env() == :dev do
    defp dev_children do
      if System.get_env("TIDEWAVE_REPL") == "true" and Code.ensure_loaded?(Bandit) do
        ensure_tidewave_started()
        port = String.to_integer(System.get_env("TIDEWAVE_PORT", "10001"))
        [{Bandit, plug: Tidewave, port: port}]
      else
        []
      end
    end

    defp ensure_tidewave_started do
      case Application.ensure_all_started(:tidewave) do
        {:ok, _} -> :ok
        {:error, _} -> :ok
      end
    end
  else
    defp dev_children, do: []
  end
end
