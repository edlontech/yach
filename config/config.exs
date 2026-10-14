import Config

config :sycophant, :tesla, adapter: {Tesla.Adapter.Quiver, name: Sycophant.Quiver}

# Anubis logs transport details, including resolved MCP headers; secrets must never reach a log.
config :anubis_mcp, log: false

import_config "db.exs"
import_config "observability.exs"

if config_env() == :test do
  config :yach, plugins_home: Path.join(System.tmp_dir!(), "yach_test_home")
  config :yach, auth_dir: Path.join(System.tmp_dir!(), "yach_test_auth")
end
