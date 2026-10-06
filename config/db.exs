import Config

config :yach,
  ecto_repos: [Yach.Repo],
  generators: [timestamp_type: :utc_datetime]

config :yach, Yach.Repo,
  pool_size: 1,
  busy_timeout: 5_000,
  database: Path.expand("~/.yach/yach.db")

if config_env() == :test do
  config :yach, Yach.Repo,
    database: Path.join(System.tmp_dir!(), "yach_test.db"),
    pool: Ecto.Adapters.SQL.Sandbox
end
