defmodule Yach.Umbrella.MixProject do
  use Mix.Project

  @version "0.2.0"

  def project do
    [
      apps_path: "apps",
      version: @version,
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      dialyzer: [plt_add_apps: [:mix], plt_local_path: "priv/plts", plt_core_path: "priv/plts"],
      releases: releases(),
      deps: deps(),
      name: "Yach",
      source_url: "https://github.com/edlontech/yach",
      docs: docs()
    ]
  end

  # `yach plugins install` runs Mix in child VMs from the release itself, so
  # the release ships Mix and the OTP tools a dependency build needs. They are
  # never loaded into Yach's own VM; `Yach.Toolchain` links them for children.
  @toolchain_apps [
    mix: :none,
    ex_unit: :none,
    tools: :none,
    parsetools: :none,
    syntax_tools: :none
  ]

  # Burrito wraps the release in a single binary that extracts it on first run
  # and boots it, which runs `YachTui.CLI` from `YachTui.Application`. The
  # binary reuses an extracted release with the same version, so each build
  # gets its own pre-release version; a newer one also removes older ones.
  defp releases do
    [
      yach: [
        version: "#{@version}-build.#{System.os_time(:second)}",
        include_executables_for: [:unix],
        applications:
          [yach: :permanent, yach_sdk: :permanent, yach_tui: :permanent] ++ @toolchain_apps,
        steps: [:assemble, &copy_boot_files/1, &Burrito.wrap/1],
        burrito: [targets: burrito_targets()]
      ]
    ]
  end

  # The binary ships the ERTS of the OTP that builds it, so it only targets
  # the build host: `yach_darwin_aarch64`, `yach_linux_x86_64` and so on.
  defp burrito_targets do
    {_family, os} = :os.type()
    [arch | _] = :erlang.system_info(:system_architecture) |> to_string() |> String.split("-")
    cpu = if arch == "arm64", do: :aarch64, else: String.to_atom(arch)

    [{:"#{os}_#{cpu}", os: os, cpu: cpu, custom_erts: to_string(:code.root_dir())}]
  end

  # Plugin peers and builds boot with `-boot start_clean` from the toolchain
  # root, whose `bin/` links the release's `bin/`, and rebar3 (an escript)
  # boots with `no_dot_erlang`. Mix releases ship neither, so copy them in.
  defp copy_boot_files(release) do
    for boot <- ["start_clean.boot", "no_dot_erlang.boot"] do
      source = Path.join([to_string(:code.root_dir()), "bin", boot])
      File.cp!(source, Path.join([release.path, "bin", boot]))
    end

    release
  end

  defp deps do
    [
      {:burrito, "~> 1.6", runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:doctor, "~> 0.22", only: :dev},
      {:ex_check, "~> 0.16", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false},
      {:mix_audit, ">= 0.0.0", only: [:dev, :test], runtime: false},
      {:oeditus_credo, "~> 0.8", only: [:dev], runtime: false},
      {:recode, "~> 0.8", only: [:dev, :test], runtime: false}
    ]
  end

  @guides [
    introduction: [
      {"guides/getting-started.md", title: "Getting Started"},
      {"guides/using-the-tui.md", title: "Using the TUI"},
      {"guides/configuration.md", title: "Configuration"},
      {"guides/models-and-sign-in.md", title: "Models and Sign-in"}
    ],
    features: [
      {"guides/permissions.md", title: "Permissions"},
      {"guides/agents.md", title: "Agents"},
      {"guides/panels.md", title: "Panels"},
      {"guides/memory.md", title: "Memory"},
      {"guides/background-jobs.md", title: "Background Jobs"},
      {"guides/codemode.md", title: "Codemode"},
      {"guides/mcp.md", title: "MCP Servers"},
      {"guides/a2a.md", title: "A2A Agents"}
    ],
    plugins: [
      {"guides/plugins.md", title: "Plugins"},
      {"guides/writing-plugins.md", title: "Writing Plugins"}
    ]
  ]

  defp docs do
    guides = Enum.flat_map(@guides, &elem(&1, 1))
    group = fn key -> Enum.map(@guides[key], &elem(&1, 0)) end

    [
      main: "readme",
      extras: [{"README.md", title: "Overview"} | guides],
      groups_for_extras: [
        Introduction: group.(:introduction),
        Features: group.(:features),
        Plugins: group.(:plugins)
      ],
      groups_for_modules: [
        "Plugin SDK": [
          Yach.Plugin,
          Yach.Tool,
          Yach.Command,
          Yach.Hook,
          Yach.Listener,
          Yach.UI,
          Yach.SDK,
          Yach.SDK.Session,
          Yach.SDK.Auth
        ],
        Sessions: [
          Yach.Sessions,
          Yach.Session,
          Yach.Event,
          ~r/^Yach\.Session\./,
          Yach.Instructions,
          Yach.Todo,
          Yach.Usage,
          Yach.VCS
        ],
        "Agents and Teams": [Yach.Agent, Yach.Agents, Yach.Team, Yach.Teams, Yach.Team.Server],
        Tools: [
          Yach.Tools,
          ~r/^Yach\.Tools\./,
          ~r/^Yach\.Tool\./,
          ~r/^Yach\.Codemode/,
          Yach.Panel,
          Yach.Panels
        ],
        Commands: [Yach.Commands, ~r/^Yach\.Commands\./, ~r/^Yach\.Command\./],
        Hooks: [Yach.Hooks, Yach.Listeners],
        "Permissions and Trust": [~r/^Yach\.Permissions/, Yach.ProjectTrust, Yach.Path],
        "Models and Auth": [
          Yach.Provider,
          Yach.Models,
          Yach.Prompt,
          Yach.Prompt.Images,
          Yach.PromptCache,
          ~r/^Yach\.Auth\./
        ],
        MCP: [~r/^Yach\.MCP/],
        Plugins: [
          Yach.Plugins,
          ~r/^Yach\.Plugin\./,
          ~r/^Yach\.SDK\./,
          Yach.Distribution,
          Yach.Distribution.Epmd,
          Yach.Toolchain
        ],
        Configuration: [Yach.Settings, Yach.Skill, Yach.Skills, Yach.Frontmatter],
        Infrastructure: [Yach.Application, Yach.Repo, Yach.Store, ~r/^Yach\.Store\./],
        "Terminal Client": [~r/^YachTui/],
        Errors: [Yach.Error, ~r/^Yach\.Error\./]
      ],
      nest_modules_by_prefix: [
        Yach.Error,
        Yach.Tools,
        Yach.Commands,
        Yach.Store,
        Yach.Auth,
        Yach.Permissions,
        YachTui
      ]
    ]
  end
end
