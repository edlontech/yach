import Config

config :sycophant, :tesla, adapter: {Tesla.Adapter.Quiver, name: Sycophant.Quiver}

import_config "db.exs"
import_config "observability.exs"

if config_env() == :test do
  config :yach, plugins_home: Path.join(System.tmp_dir!(), "yach_test_home")
end
