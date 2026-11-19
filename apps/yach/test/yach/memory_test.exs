defmodule Yach.MemoryTest do
  use ExUnit.Case, async: true

  alias Yach.Memory

  @moduletag :tmp_dir

  setup %{tmp_dir: cwd} do
    on_exit(fn -> File.rm_rf!(Memory.dir(cwd)) end)
    %{cwd: cwd}
  end

  test "save, list, read and delete round-trip", %{cwd: cwd} do
    assert {:ok, path} =
             Memory.save(
               cwd,
               "commit-style",
               ~s(One line: "short", no body),
               "preference",
               "Why."
             )

    assert Path.dirname(path) == Memory.dir(cwd)
    assert {:ok, _} = Memory.save(cwd, "vcs", "Use jj", "decision", "Colocated repo.\n")

    assert [
             %{name: "vcs", type: "decision", description: "Use jj"},
             %{
               name: "commit-style",
               type: "preference",
               description: ~s(One line: "short", no body)
             }
           ] = Memory.list(cwd)

    assert {:ok, text} = Memory.read(cwd, "vcs")

    assert {:ok, %{"name" => "vcs", "type" => "decision"}, "\nColocated repo.\n"} =
             Yach.Frontmatter.parse(text)

    assert :ok = Memory.delete(cwd, "vcs")
    assert {:error, "unknown memory: vcs"} = Memory.read(cwd, "vcs")
    assert {:error, "unknown memory: vcs"} = Memory.delete(cwd, "vcs")
  end

  test "memories are per project", %{cwd: cwd} do
    other = Path.join(cwd, "other")
    on_exit(fn -> File.rm_rf!(Memory.dir(other)) end)

    {:ok, _} = Memory.save(cwd, "a", "A", "detail", "")
    assert Memory.list(other) == []
  end

  test "rejects bad names, types and empty descriptions", %{cwd: cwd} do
    assert {:error, "name must be" <> _} = Memory.save(cwd, "../escape", "x", "detail", "")
    assert {:error, "name must be" <> _} = Memory.save(cwd, "Upper", "x", "detail", "")
    assert {:error, "type must be" <> _} = Memory.save(cwd, "a", "x", "other", "")
    assert {:error, "description must" <> _} = Memory.save(cwd, "a", " ", "detail", "")
    refute File.exists?(Memory.dir(cwd))
  end

  test "skips files without a name and description", %{cwd: cwd} do
    {:ok, _} = Memory.save(cwd, "good", "Good", "detail", "")
    File.write!(Path.join(Memory.dir(cwd), "broken.md"), "no frontmatter")
    File.write!(Path.join(Memory.dir(cwd), "partial.md"), "---\nname: partial\n---\nbody")

    assert [%{name: "good"}] = Memory.list(cwd)
  end

  test "prompt lists the index, or nothing when empty", %{cwd: cwd} do
    assert Memory.prompt([]) == ""

    {:ok, _} = Memory.save(cwd, "a", "Uses <tags> & quotes", "detail", "secret body")
    text = Memory.prompt(Memory.list(cwd))

    assert text =~ "# Memory"
    assert text =~ ~s(<memory name="a" type="detail">Uses &lt;tags&gt; &amp; quotes</memory>)
    refute text =~ "secret body"
  end
end
