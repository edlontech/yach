defmodule Yach.Application do
  @moduledoc """
  Starts the persistent headless runtime after applying migrations, loading
  API keys stored in the OS keychain (`ApiKey.load/0`) and registering
  `Yach.Auth.Claude.Request` as Sycophant's `anthropic` auth strategy.

  Before anything else it removes the variables exported by the `erl` launcher
  and the release script (`ROOTDIR`, `BINDIR`, `EMU`, `PROGNAME`, `RELEASE_*`)
  from the OS environment. In releases it also removes the release's `bin` and
  `erts-VSN/bin` entries from `PATH`, leaving the user's paths in their order.
  Every process Yach spawns inherits that environment,
  and those values point at Yach's install, which breaks `erl`, `mix` and
  releases in the user's projects (and would expose `RELEASE_COOKIE`).
  """
  use Application
  require Logger
  alias Yach.Auth.ApiKey

  @impl true
  def start(_type, _args) do
    drop_launcher_env()
    config = Application.fetch_env!(:yach, Yach.Repo)
    File.mkdir_p!(Path.dirname(Keyword.fetch!(config, :database)))

    migrate!()
    load_settings()

    if Application.get_env(:yach, :load_api_keys, true), do: ApiKey.load()
    Sycophant.Registry.register_auth!(:anthropic, Yach.Auth.Claude.Request)

    Supervisor.start_link(
      [
        Yach.Repo,
        Yach.Permissions.Policies,
        {Task.Supervisor, name: Yach.Auth.Tasks},
        Yach.Auth.ChatGPT,
        Yach.Auth.Claude,
        Yach.MCP.OAuth,
        Yach.Tool.Registry,
        {Registry, keys: :unique, name: Yach.Codemode.Registry},
        Yach.Tools,
        Yach.Command.Registry,
        Yach.Commands,
        Yach.Session.Registry,
        Yach.Session.PubSub,
        Yach.Plugin.RuntimeSupervisor,
        Yach.MCP.Supervisor,
        Yach.A2A.Directory,
        Yach.Sessions,
        Yach.Teams
      ] ++ dev_children(),
      strategy: :one_for_one,
      name: Yach.Supervisor
    )
  end

  # Migrations run on a single, non-sandboxed connection. SQLite takes the file
  # lock on the first write, so a pool of two connections booting against a
  # brand new database races itself and logs "database is locked".
  defp migrate! do
    {:ok, _pid} = Yach.Repo.start_link(pool: DBConnection.ConnectionPool, pool_size: 1)

    try do
      Ecto.Migrator.run(Yach.Repo, :up, all: true)
    after
      Yach.Repo.stop()
    end
  end

  defp load_settings do
    with {:ok, warnings} <- Yach.Settings.load(),
         do: Enum.each(warnings, &Logger.warning("ignoring setting #{&1}"))
  end

  defp drop_launcher_env do
    if root = System.get_env("RELEASE_ROOT") do
      bins = [
        Path.join(root, "bin"),
        Path.join(root, "erts-#{:erlang.system_info(:version)}/bin")
      ]

      if path = System.get_env("PATH") do
        path = path |> String.split(":") |> Enum.reject(&(&1 in bins)) |> Enum.join(":")
        System.put_env("PATH", path)
      end
    end

    for {name, _} <- System.get_env(),
        name in ~w(ROOTDIR BINDIR EMU PROGNAME) or String.starts_with?(name, "RELEASE_"),
        do: System.delete_env(name)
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
