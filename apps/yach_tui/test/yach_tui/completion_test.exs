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
end
