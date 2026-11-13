defmodule YachTui.SelectionTest do
  use ExUnit.Case, async: true

  alias ExRatatui.Layout.Rect
  alias YachTui.Selection

  @area %Rect{x: 0, y: 0, width: 20, height: 5}
  @screen Enum.join(["  first line", "  def f do", "    :ok", "  end", "status"], "\n")

  defp select(from, to),
    do:
      @area
      |> Selection.new(elem(from, 0), elem(from, 1))
      |> Selection.extend(elem(to, 0), elem(to, 1))

  test "a drag runs in reading order whichever way it goes" do
    assert Selection.text(select({4, 0}, {5, 0}), @screen) == "rs"
    assert Selection.text(select({5, 0}, {4, 0}), @screen) == "rs"
  end

  test "full rows drop their shared indent and trailing blanks" do
    assert Selection.text(select({0, 1}, {19, 3}), @screen) == "def f do\n  :ok\nend"
  end

  test "a row started mid-line keeps its text and the rest is dedented" do
    assert Selection.text(select({8, 0}, {19, 2}), @screen) == "line\ndef f do\n  :ok"
  end

  test "the cursor stays inside the area" do
    s = select({3, 1}, {99, 99})
    assert s.cursor == {19, 4}
  end

  test "rects cover the start row from the anchor, middle rows fully and the end row to the cursor" do
    assert Selection.rects(select({3, 0}, {3, 0})) == []

    assert Selection.rects(select({5, 2}, {3, 0})) == [
             %Rect{x: 3, y: 0, width: 17, height: 1},
             %Rect{x: 0, y: 1, width: 20, height: 1},
             %Rect{x: 0, y: 2, width: 6, height: 1}
           ]
  end
end
