defmodule YachTui.DiffViewTest do
  use ExUnit.Case, async: true

  alias ExRatatui.Layout.Rect
  alias ExRatatui.Style
  alias YachTui.DiffView

  @files [
    %{
      path: "lib/a.ex",
      added: 1,
      removed: 1,
      lines: ["@@ -1,2 +1,2 @@", " keep", "-old", "+new"]
    },
    %{path: "bin.dat", added: 0, removed: 0, lines: []}
  ]

  defp text(line), do: Enum.map_join(line.spans, & &1.content)
  defp spans(line), do: Enum.map(line.spans, &{&1.content, &1.style})

  defp draw(widgets, width, height) do
    terminal = ExRatatui.init_test_terminal(width, height)
    :ok = ExRatatui.draw(terminal, widgets)
    ExRatatui.get_buffer_content(terminal)
  end

  test "each file is a header with its counts followed by its coloured hunks" do
    lines = DiffView.lines(@files, 40)

    assert Enum.map(lines, &text/1) ==
             ["lib/a.ex +1 -1", "@@ -1,2 +1,2 @@", " keep", "-old", "+new", "", "bin.dat +0 -0"]

    assert DiffView.height(@files) == 7
    assert {"+1", %Style{fg: :green}} in spans(hd(lines))
    assert {"-1", %Style{fg: :red}} in spans(hd(lines))
    assert spans(Enum.at(lines, 3)) == [{"-old", %Style{fg: :red}}]
    assert spans(Enum.at(lines, 4)) == [{"+new", %Style{fg: :green}}]
  end

  test "a file whose lines were capped ends with a truncation row" do
    capped = [%{path: "big.txt", added: 5, removed: 0, lines: ["@@ -0,0 +1,5 @@", "+one"]}]

    assert capped |> DiffView.lines(40) |> Enum.map(&text/1) ==
             ["big.txt +5 -0", "@@ -0,0 +1,5 @@", "+one", "… diff truncated"]

    assert DiffView.height(capped) == 4
  end

  test "a path wider than the panel keeps its tail and tabs become spaces" do
    file = %{path: "apps/yach/lib/yach/session/server.ex", added: 1, removed: 0, lines: ["+\tx"]}

    assert [header, line] = DiffView.lines([file], 20)
    assert text(header) == "…ion/server.ex +1 -0"
    assert text(line) == "+    x"
  end

  test "the block is titled with the totals and shows the rows from the scroll offset" do
    area = %Rect{x: 0, y: 0, width: 40, height: 5}
    screen = draw(DiffView.widgets(@files, 2, area, false), 40, 5)

    assert screen =~ "changes · 2 files +1 -1"
    assert screen =~ "keep"
    assert screen =~ "+new"
    refute screen =~ "@@"
  end

  test "a scroll offset past the end shows the last rows" do
    area = %Rect{x: 0, y: 0, width: 40, height: 5}
    screen = draw(DiffView.widgets(@files, 99, area, true), 40, 5)

    assert screen =~ "bin.dat"
    assert screen =~ "+new"
    refute screen =~ "keep"
  end
end
