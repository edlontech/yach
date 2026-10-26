defmodule Yach.SkillsTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog

  alias Yach.Skill
  alias Yach.Skills

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    cwd = Path.join(tmp, "project")
    home = Path.join(tmp, "home")
    File.mkdir_p!(cwd)
    File.mkdir_p!(home)
    %{cwd: cwd, home: home}
  end

  test "lists a project skill with its absolute paths", %{cwd: cwd, home: home} do
    write_skill(cwd, ".yach/skills", "elixir", "Elixir help")

    assert [
             %Skill{name: "elixir", description: "Elixir help", scope: :project_yach, body: nil} =
               skill
           ] =
             Skills.list(cwd, home: home, trusted?: true, plugin_dirs: [])

    assert skill.dir == Path.join(cwd, ".yach/skills/elixir")
    assert skill.path == Path.join(cwd, ".yach/skills/elixir/SKILL.md")
  end

  test "project wins over home, yach over agents, first name wins", %{cwd: cwd, home: home} do
    write_skill(home, ".agents/skills", "a", "home agents")
    write_skill(home, ".yach/skills", "a", "home yach")
    write_skill(cwd, ".agents/skills", "a", "project agents")
    write_skill(cwd, ".yach/skills", "a", "project yach")
    write_skill(home, ".agents/skills", "z", "only global")
    write_skill(cwd, ".agents/skills", "b", "project only")

    assert Skills.list(cwd, home: home, trusted?: true, plugin_dirs: [])
           |> Enum.map(&{&1.name, &1.scope}) == [
             {"a", :project_yach},
             {"b", :project_agents},
             {"z", :home_agents}
           ]
  end

  test "skips malformed skills and keeps scanning", %{cwd: cwd, home: home} do
    root = Path.join(cwd, ".yach/skills")
    File.mkdir_p!(Path.join(root, "no-skill-file"))
    write_raw(root, "no-frontmatter", "# Just markdown\n")

    write_raw(
      root,
      "empty-description",
      "---\nname: empty-description\ndescription: \"\"\n---\nbody\n"
    )

    write_raw(root, "bad-yaml", "---\nname: [unclosed\n---\nbody\n")
    write_skill(cwd, ".yach/skills", "good", "fine")

    log =
      capture_log(fn ->
        assert Skills.list(cwd, home: home, trusted?: true, plugin_dirs: [])
               |> Enum.map(& &1.name) == ["good"]
      end)

    assert log =~ "bad-yaml/SKILL.md"
    assert log =~ "no-frontmatter/SKILL.md"
  end

  test "parse/1 accepts CRLF fences and quoted multi-line descriptions" do
    content = "---\r\nname: x\r\ndescription: \"one\r\n  two\"\r\n---\r\n# Body\r\n"
    assert {:ok, %{name: "x", description: "one two"}, "# Body\r\n"} = Skills.parse(content)
    assert {:error, "missing frontmatter"} = Skills.parse("# no fence\n")
    assert {:error, "invalid frontmatter"} = Skills.parse("---\nname: x\n")
  end

  test "load/1 fills the body without the frontmatter and fetch/3 finds by name", %{
    cwd: cwd,
    home: home
  } do
    write_skill(cwd, ".yach/skills", "demo", "d", "# Demo\n\nSteps.\n")

    assert {:ok, skill} = Skills.fetch(cwd, "demo", home: home, trusted?: true, plugin_dirs: [])
    assert {:ok, %Skill{body: "# Demo\n\nSteps.\n"}} = Skills.load(skill)
    assert :error = Skills.fetch(cwd, "nope", home: home, trusted?: true, plugin_dirs: [])
    assert {:error, "cannot read " <> _} = Skills.load(%{skill | path: Path.join(cwd, "gone")})
  end

  test "an empty project and home list nothing", %{cwd: cwd, home: home} do
    assert Skills.list(cwd, home: home, trusted?: true, plugin_dirs: []) == []
  end

  test "catalog marks blacklisted skills and enabled/2 drops them", %{cwd: cwd, home: home} do
    write_skill(cwd, ".yach/skills", "alpha", "first")
    write_skill(cwd, ".yach/skills", "beta", "second")

    opts = [home: home, trusted?: true, plugin_dirs: [], disabled: ["beta"]]

    assert Skills.catalog(cwd, opts) |> Enum.map(&{&1.name, &1.enabled}) == [
             {"alpha", true},
             {"beta", false}
           ]

    assert Skills.enabled(cwd, opts) |> Enum.map(& &1.name) == ["alpha"]
    assert Skills.catalog(cwd, Keyword.put(opts, :disabled, [])) |> Enum.all?(& &1.enabled)
  end

  defp write_raw(root, dir, content) do
    File.mkdir_p!(Path.join(root, dir))
    File.write!(Path.join([root, dir, "SKILL.md"]), content)
  end

  defp write_skill(root, rel, dir, description, body \\ "# Body\n") do
    skill_dir = Path.join([root, rel, dir])
    File.mkdir_p!(skill_dir)
    frontmatter = "---\nname: #{dir}\ndescription: #{description}\n---\n"
    File.write!(Path.join(skill_dir, "SKILL.md"), frontmatter <> body)
    skill_dir
  end
end
