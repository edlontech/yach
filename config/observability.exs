import Config

config :logger, :default_formatter, format: "$time $metadata[$level] $message\n"

if config_env() == :test do
  config :logger, level: :warning
end
