defmodule Yach.Umbrella.MixProject do
  use Mix.Project

  def project do
    [
      apps_path: "apps",
      version: "0.1.0",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      dialyzer: [plt_add_apps: [:mix]],
      releases: releases(),
      deps: deps()
    ]
  end

  defp releases do
    [
      yach: [
        include_executables_for: [:unix],
        applications: [yach: :permanent, yach_sdk: :permanent, yach_tui: :permanent],
        overlays: ["rel/overlays"]
      ]
    ]
  end

  defp deps do
    [
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:doctor, "~> 0.22", only: :dev},
      {:ex_check, "~> 0.16", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:mix_audit, ">= 0.0.0", only: [:dev, :test], runtime: false},
      {:oeditus_credo, "~> 0.8", only: [:dev], runtime: false},
      {:recode, "~> 0.8", only: [:dev, :test], runtime: false}
    ]
  end
end
