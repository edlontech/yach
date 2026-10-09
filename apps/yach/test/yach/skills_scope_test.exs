defmodule Yach.SkillsScopeTest do
  use ExUnit.Case, async: true

  alias Yach.Skills

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    cwd = Path.join(tmp, "project")
    home = Path.join(tmp, "home")
    plugin = Path.join(tmp, "artifact/resources/0")
    write_skill(cwd, ".yach/skills", "yach_project")
    write_skill(cwd, ".agents/skills", "agents_project")
    write_skill(home, ".yach/skills", "shared")
    write_skill(plugin, "", "shared")
    write_skill(plugin, "", "from_plugin")
    %{cwd: cwd, home: home, plugin: plugin}
  end

  test "project skills are hidden until the project is trusted", %{cwd: cwd, home: home} do
    names = fn trusted? ->
      cwd |> Skills.list(home: home, trusted?: trusted?, plugin_dirs: []) |> Enum.map(& &1.name)
    end

    assert names.(false) == ["shared"]
    assert names.(true) == ["yach_project", "agents_project", "shared"]
  end

  test "plugin skill dirs come after home and lose name clashes", %{
    cwd: cwd,
    home: home,
    plugin: plugin
  } do
    skills = Skills.list(cwd, home: home, trusted?: false, plugin_dirs: [{"p", plugin}])

    assert Enum.map(skills, &{&1.name, &1.scope, &1.plugin}) == [
             {"shared", :home_yach, nil},
             {"from_plugin", :plugin, "p"}
           ]

    assert List.last(Skills.dirs(cwd, home, trusted?: false, plugin_dirs: [{"p", plugin}])) ==
             {:plugin, plugin, "p"}
  end

  defp write_skill(root, sub, name) do
    dir = Path.join([root, sub, name])
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "SKILL.md"), "---\nname: #{name}\ndescription: d\n---\nbody\n")
  end
end
