import Config

config :yach,
  ecto_repos: [Yach.Repo],
  generators: [timestamp_type: :utc_datetime]
