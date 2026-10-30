defmodule Yach.Tools.SkillTest do
  use Yach.DataCase

  alias Yach.Tools.Skill

  @moduletag :tmp_dir

  setup %{tmp_dir: cwd} do
    :ok = Yach.ProjectTrust.grant(cwd)
    dir = Path.join(cwd, ".yach/skills/demo")
    File.mkdir_p!(dir)
    path = Path.join(dir, "SKILL.md")
    File.write!(path, "---\nname: demo\ndescription: Demo skill\n---\n# Demo\n\nFollow me.\n")
    %{ctx: %{cwd: cwd}, path: path, dir: dir}
  end

  test "returns the skill body with its path and folder", %{ctx: ctx, path: path, dir: dir} do
    assert {:ok, text} = Skill.call(%{"name" => "demo"}, ctx)

    assert text ==
             "<skill name=\"demo\" path=\"#{path}\">\n# Demo\n\nFollow me.\n</skill>\n" <>
               "Relative paths in this skill resolve against #{dir}"
  end

  test "refuses unknown, disabled and missing names", %{ctx: ctx} do
    assert {:error, "unknown or disabled skill: nope"} = Skill.call(%{"name" => "nope"}, ctx)
    assert {:error, "missing name"} = Skill.call(%{}, ctx)

    :ok = Yach.Skills.set_enabled("demo", false)
    assert {:error, "unknown or disabled skill: demo"} = Skill.call(%{"name" => "demo"}, ctx)
  end
end
