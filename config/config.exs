import Config

config :sycophant, :tesla, adapter: {Tesla.Adapter.Quiver, name: Sycophant.Quiver}

import_config "db.exs"
import_config "observability.exs"
