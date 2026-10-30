import Config

config :yach,
  ecto_repos: [Yach.Repo],
  generators: [timestamp_type: :utc_datetime]

config :yach, Yach.Repo,
  pool_size: 1,
  busy_timeout: 5_000,
  journal_mode: :wal,
  database: Path.expand("~/.yach/yach.db")

if config_env() == :test do
  # One database per test VM, so concurrent runs (workspaces, agents) never share
  # state. NOTE: files are left in the OS temp dir, which the OS cleans up.
  config :yach, Yach.Repo,
    database: Path.join(System.tmp_dir!(), "yach_test_#{System.pid()}.db"),
    pool: Ecto.Adapters.SQL.Sandbox
end
