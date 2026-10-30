defmodule Yach.AgentsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Yach.Agents

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    %{cwd: Path.join(tmp, "project"), home: Path.join(tmp, "home")}
  end

  test "honors precedence and trust", %{cwd: cwd, home: home} do
    for {root, folder, label} <- [
          {cwd, ".yach/agents", "project yach"},
          {cwd, ".agents/agents", "project agents"},
          {home, ".yach/agents", "home yach"},
          {home, ".agents/agents", "home agents"}
        ] do
      write_agent(root, folder, "same", "description: #{label}\n")
      write_agent(root, folder, String.replace(label, " ", "-"), "description: unique\n")
    end

    opts = [home: home, trusted?: true, plugin_dirs: []]
    assert {:ok, agent} = Agents.fetch(cwd, "same", opts)
    assert agent.description == "project yach"
    assert agent.scope == :project_yach
    assert agent.path == Path.join(cwd, ".yach/agents/same.md")
    assert agent.body == "# Prompt\n"
    assert agent.tools == ["*"]
    assert agent.allowed_subagents == []
    assert agent.isolation == :none
    assert agent.plugin == nil

    assert Enum.map(Agents.list(cwd, opts), & &1.scope) ==
             [:project_yach, :project_yach, :project_agents, :home_yach, :home_agents, :builtin]

    assert {:ok, %{description: "home yach"}} =
             Agents.fetch(cwd, "same", home: home, trusted?: false, plugin_dirs: [])

    assert Enum.all?(
             Agents.list(cwd, home: home, trusted?: false, plugin_dirs: []),
             &(&1.scope in [:home_yach, :home_agents, :builtin])
           )

    assert :error = Agents.fetch(cwd, "missing", opts)

    assert [%{name: "general-purpose", scope: :builtin}] =
             Agents.list(Path.join(cwd, "empty"),
               home: Path.join(home, "empty"),
               trusted?: false,
               plugin_dirs: []
             )
  end

  test "parses optional fields and trims both list formats", %{cwd: cwd, home: home} do
    write_agent(cwd, ".yach/agents", "configured", """
    description: Useful agent
    display_name: Researcher
    color: "#00AFaf"
    model: anthropic:claude
    effort: high
    mode: auto
    max_turns: 12
    tools: " *, codebase-memory-mcp__search_graph "
    allowed_subagents: [" helper ", " reviewer "]
    isolation: workspace
    idle_timeout: 2m
    budget_warning: 0.7
    unknown: ignored
    """)

    assert {:ok, agent} =
             Agents.fetch(cwd, "configured", home: home, trusted?: true, plugin_dirs: [])

    assert agent.display_name == "Researcher"
    assert agent.color == "#00AFaf"
    assert agent.model == "anthropic:claude"
    assert agent.effort == :high
    assert agent.mode == :auto
    assert agent.max_turns == 12
    assert agent.tools == ["*", "codebase-memory-mcp__search_graph"]
    assert agent.allowed_subagents == ["helper", "reviewer"]
    assert agent.isolation == :workspace
    assert agent.idle_timeout == 120_000
    assert agent.budget_warning == 0.7

    for {name, duration, expected} <- [{"seconds", "5s", 5_000}, {"hours", "1h", 3_600_000}] do
      write_agent(
        cwd,
        ".yach/agents",
        name,
        "description: d\nidle_timeout: #{duration}\ntools: [\" read \"]\nallowed_subagents: ' a, b '\n"
      )

      assert {:ok, parsed} = Agents.fetch(cwd, name, home: home, trusted?: true, plugin_dirs: [])
      assert parsed.idle_timeout == expected
      assert parsed.tools == ["read"]
      assert parsed.allowed_subagents == ["a", "b"]
    end
  end

  test "skips an invalid definition and keeps the rest", %{cwd: cwd, home: home} do
    invalid = [
      {"max_turns", "lots"},
      {"isolation", "container"},
      {"mode", "unsafe"},
      {"effort", "huge"},
      {"color", "rainbow"},
      {"color", "cyan"},
      {"color", "'#fff'"},
      {"name", "' '"},
      {"description", "''"},
      {"model", "missing-provider"},
      {"tools", "[1]"},
      {"allowed_subagents", "42"},
      {"idle_timeout", "forever"},
      {"budget_warning", "1.0"}
    ]

    paths =
      for {field, value} <- invalid do
        path = Path.join(cwd, ".yach/agents/bad-#{field}.md")
        File.mkdir_p!(Path.dirname(path))
        fields = Map.merge(%{"name" => "bad-#{field}", "description" => "d"}, %{field => value})
        yaml = Enum.map_join(fields, "\n", fn {key, value} -> "#{key}: #{value}" end)
        File.write!(path, "---\n#{yaml}\n---\nbody\n")
        {field, path}
      end

    missing = Path.join(cwd, ".yach/agents/missing.md")
    File.write!(missing, "---\ndescription: d\n---\nbody\n")
    write_agent(cwd, ".yach/agents", "valid", "description: works\npath: ignored\n")

    log =
      capture_log(fn ->
        assert [%{name: "valid"}, %{name: "general-purpose", scope: :builtin}] =
                 Agents.list(cwd, home: home, trusted?: true, plugin_dirs: [])
      end)

    for {field, path} <- paths do
      assert log =~ "#{path}: {:error, \"invalid #{field}\"}"
    end

    assert log =~ missing
    assert log =~ "[warning]"
  end

  test "plugin directory overrides follow both home folders", %{cwd: cwd, home: home} do
    plugin = Path.join(cwd, "plugin")
    write_agent(home, ".agents/agents", "same", "description: home\n")
    write_agent(plugin, "agents", "same", "description: plugin\n")
    write_agent(plugin, "agents", "helper", "description: helper\n")
    dir = Path.join(plugin, "agents")
    opts = [home: home, trusted?: false, plugin_dirs: [{"example", dir}]]

    assert Agents.dirs(cwd, home, opts) == [
             {:home_yach, Path.join(home, ".yach/agents"), nil},
             {:home_agents, Path.join(home, ".agents/agents"), nil},
             {:plugin, dir, "example"},
             {:builtin, Application.app_dir(:yach, "priv/agents"), nil}
           ]

    assert [
             %{name: "same", scope: :home_agents, plugin: nil},
             %{name: "helper", scope: :plugin, plugin: "example"},
             %{name: "general-purpose", scope: :builtin, plugin: nil}
           ] = Agents.list(cwd, opts)

    assert [%{name: "same"}, %{name: "general-purpose", scope: :builtin}] =
             Agents.list(cwd, home: home, trusted?: false, plugin_dirs: [])
  end

  defp write_agent(root, folder, name, fields) do
    dir = Path.join(root, folder)
    File.mkdir_p!(dir)
    path = Path.join(dir, "#{name}.md")
    File.write!(path, "---\nname: #{name}\n" <> fields <> "---\n# Prompt\n")
    path
  end
end
