import Config

# The release resolves home paths on the machine that runs it; `db.exs` is
# evaluated where the release is built. The Burrito binary also boots the
# runtime before `YachTui.CLI` takes the terminal, so it logs to the TUI log
# file from the start.
if config_env() == :prod do
  config :yach, Yach.Repo, database: Path.expand("~/.yach/yach.db")

  config :logger, :default_handler,
    config: [file: String.to_charlist(Path.expand("~/.yach/logs/tui.log"))]
end
