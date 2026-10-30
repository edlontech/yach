defmodule Yach.SDK.MixProject do
  use Mix.Project

  def project do
    [
      app: :yach_sdk,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      description: "Contracts and runtime support for Yach plugins",
      package: [licenses: ["MIT"], links: %{}],
      deps: deps()
    ]
  end

  def application, do: [extra_applications: [:logger], mod: {Yach.SDK.Application, []}]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:recode, "~> 0.8", only: [:dev, :test], runtime: false},
      {:splode, "~> 0.3"},
      {:telemetry, "~> 1.0"}
    ]
  end
end
