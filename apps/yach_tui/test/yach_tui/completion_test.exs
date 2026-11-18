defmodule YachTui.CompletionTest do
  use ExUnit.Case, async: true

  alias YachTui.Completion

  @commands [{"/models", "switch"}, {"/new", "start"}, {"/newer", "plugin"}, {"/tools", "list"}]

  test "matches only a single slash word, by prefix" do
    assert Completion.match(@commands, "hello") == nil
    assert Completion.match(@commands, "/new x") == nil
    assert Completion.match(@commands, "/x\n") == nil
    assert %Completion{items: items} = Completion.match(@commands, "/")
    assert items == @commands
    assert %Completion{items: []} = Completion.match(@commands, "/zzz")
  end

  test "selection starts on an exact match and stays in bounds" do
    c = Completion.match(@commands, "/newer")
    assert Completion.selected(c) == "/newer"

    c = Completion.match(@commands, "/ne")
    assert Completion.selected(c) == "/new"
    assert c |> Completion.move(:up) |> Completion.selected() == "/new"
    c = c |> Completion.move(:down) |> Completion.move(:down)
    assert Completion.selected(c) == "/newer"
  end

  describe "files" do
    @paths ["lib/yach_tui/model.ex", "lib/yach_tui/view.ex", "test/model_test.exs", "mix.exs"]

    test "matches only an @ mention right before the cursor" do
      assert Completion.files(@paths, "hello") == nil
      assert Completion.files(@paths, "me@x") == nil
      assert Completion.files(@paths, "@lib done") == nil
      assert %Completion{kind: :file, query: ""} = Completion.files(@paths, "@")

      assert %Completion{query: "vie", items: [{"lib/yach_tui/view.ex", ""}]} =
               Completion.files(@paths, "look at @vie")
    end

    test "ranks file-name matches above scattered ones, then shorter paths" do
      assert Completion.fuzzy(@paths, "model") == ["lib/yach_tui/model.ex", "test/model_test.exs"]
      assert Completion.fuzzy(@paths, "MIX") == ["mix.exs"]
      assert Completion.fuzzy(@paths, "ytv") == ["lib/yach_tui/view.ex"]
      assert Completion.fuzzy(@paths, "zz") == []

      assert Completion.fuzzy(@paths, "") ==
               ["mix.exs", "lib/yach_tui/view.ex", "lib/yach_tui/model.ex", "test/model_test.exs"]
    end

    @tag :tmp_dir
    test "list_files honours ignore files", %{tmp_dir: dir} do
      System.cmd("git", ["init", "-q"], cd: dir)
      File.mkdir_p!(Path.join(dir, "lib"))
      File.write!(Path.join(dir, "lib/a.ex"), "")
      File.write!(Path.join(dir, "skip.log"), "")
      File.write!(Path.join(dir, ".gitignore"), "*.log\n")

      assert Completion.list_files(dir) == [".gitignore", "lib/a.ex"]
      assert Completion.list_files(Path.join(dir, "missing")) == []
      assert Completion.list_files(nil) == []
    end
  end
end
