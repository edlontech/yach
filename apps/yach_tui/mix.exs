defmodule YachTui.MixProject do
  use Mix.Project

  def project do
    [
      app: :yach_tui,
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

  def application, do: [extra_applications: [:logger], mod: {YachTui.Application, []}]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:recode, "~> 0.8", only: [:dev, :test], runtime: false},
      {:yach, in_umbrella: true},
      {:ex_ratatui, "~> 0.17"},
      {:mimic, "~> 2.0", only: :test}
    ]
  end
end
