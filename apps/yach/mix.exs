defmodule Yach.MixProject do
  use Mix.Project

  def project do
    [
      app: :yach,
      # x-release-please-start-version
      version: "0.1.0",
      # x-release-please-end
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application, do: [extra_applications: [:logger], mod: {Yach.Application, []}]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:bandit, "~> 1.8", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:recode, "~> 0.8", only: [:dev, :test], runtime: false},
      {:yach_sdk, in_umbrella: true},
      {:sycophant, "~> 0.8"},
      {:hush_os_keychain, "~> 0.1"},
      {:ex_json_schema, "~> 0.11"},
      {:ex_cedar, "~> 0.1"},
      {:tidewave, "~> 0.5", only: :dev, runtime: false},
      {:quiver, "~> 0.4"},
      {:gen_state_machine, "~> 3.0"},
      {:splode, "~> 0.3"},
      {:ecto_sql, "~> 3.13"},
      {:ecto_sqlite3, "~> 0.24"},
      {:sqlite_vec, "~> 0.1"},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_poller, "~> 1.0"},
      {:phoenix_pubsub, "~> 2.1"},
      {:yaml_elixir, "~> 2.12"},
      {:anubis_mcp, "~> 2.1"},
      {:assent, "~> 0.4"},
      {:dune, "~> 0.3.18"},
      {:text_diff, "~> 0.1"},
      {:mimic, "~> 2.0", only: :test}
    ]
  end
end
