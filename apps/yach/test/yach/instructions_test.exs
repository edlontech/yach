defmodule Yach.InstructionsTest do
  use ExUnit.Case, async: true

  alias Yach.Instructions

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    cwd = Path.join(tmp, "project")
    home = Path.join(tmp, "home")
    File.mkdir_p!(cwd)
    File.mkdir_p!(Path.join(home, ".yach"))
    %{cwd: cwd, home: home}
  end

  test "lists global then project AGENTS.md, trimmed", %{cwd: cwd, home: home} do
    File.write!(Path.join(home, ".yach/AGENTS.md"), "global rules\n")
    File.write!(Path.join(cwd, "AGENTS.md"), "\nproject rules\n")

    assert Instructions.list(cwd, home: home, trusted?: true) == [
             {Path.join(home, ".yach/AGENTS.md"), "global rules"},
             {Path.join(cwd, "AGENTS.md"), "project rules"}
           ]
  end

  test "skips the project file until the project is trusted", %{cwd: cwd, home: home} do
    File.write!(Path.join(home, ".yach/AGENTS.md"), "global rules")
    File.write!(Path.join(cwd, "AGENTS.md"), "project rules")

    assert Instructions.list(cwd, home: home, trusted?: false) == [
             {Path.join(home, ".yach/AGENTS.md"), "global rules"}
           ]
  end

  test "skips missing and blank files", %{cwd: cwd, home: home} do
    File.write!(Path.join(cwd, "AGENTS.md"), "  \n")

    assert Instructions.list(cwd, home: home, trusted?: true) == []
  end
end
