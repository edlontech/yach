defmodule YachTui.PanelViewTest do
  use ExUnit.Case, async: true

  alias ExRatatui.Style
  alias YachTui.PanelView

  @panel %{
    title: "Test board",
    updated_by: "reviewer",
    fields: [
      %{label: "suite", type: "status", value: "ok"},
      %{label: "failures", type: "number", value: 0, unit: nil},
      %{label: "cov", type: "number", value: 82.5, unit: "%"},
      %{label: "progress", type: "progress", value: %{"current" => 12, "total" => 16}},
      %{label: "failing", type: "list", value: ["a", "b"]},
      %{label: "note", type: "text", value: nil}
    ]
  }

  defp text(line), do: Enum.map_join(line.spans, & &1.content)
  defp spans(line), do: Enum.map(line.spans, &{&1.content, &1.style})

  test "renders every inline field type, units and unset fields on one line" do
    line = PanelView.line(@panel.fields, 120)

    assert text(line) ==
             "suite ok · failures 0 · cov 82.5% · progress ▰▰▰▱ 12/16 · failing (2) · note -"

    assert {"ok", %Style{fg: :green}} in spans(line)

    for {status, style} <- [
          {"warn", %Style{fg: :yellow}},
          {"fail", %Style{fg: :red}},
          {"pending", %Style{modifiers: [:dim]}}
        ] do
      one = [%{label: "s", type: "status", value: status}]
      assert {status, style} in spans(PanelView.line(one, 80))
    end
  end

  test "progress with total 0 renders an empty bar and 0/0" do
    one = [%{label: "p", type: "progress", value: %{"current" => 0, "total" => 0}}]
    assert text(PanelView.line(one, 80)) == "p ▱▱▱▱ 0/0"
  end

  test "a zero-width area yields only the ellipsis" do
    assert text(PanelView.line(@panel.fields, 0)) == "…"
  end

  test "a long panel line is cut to the width with an ellipsis" do
    line = PanelView.line(@panel.fields, 30)
    assert String.length(text(line)) <= 30
    assert String.ends_with?(text(line), "…")
    assert text(PanelView.line(@panel.fields, 200)) == text(PanelView.line(@panel.fields, 120))
  end

  test "shows a dimmed source approval status in the block title" do
    panel = Map.put(@panel, :source_status, "not approved")
    area = %ExRatatui.Layout.Rect{x: 0, y: 0, width: 60, height: 3}
    terminal = ExRatatui.init_test_terminal(60, 3)

    [{block, ^area} | _] = widgets = PanelView.widgets(panel, area)
    :ok = ExRatatui.draw(terminal, widgets)
    [title | _] = terminal |> ExRatatui.get_buffer_content() |> String.split("\n")

    assert title =~ "Test board"
    assert title =~ "not approved"
    assert title =~ "reviewer"

    assert Enum.any?(
             block.titles,
             &match?(%{content: " not approved ", style: %Style{modifiers: [:dim]}}, &1)
           )
  end

  test "shows source errors in red in the block title" do
    panel = Map.put(@panel, :source_status, "error: boom")
    area = %ExRatatui.Layout.Rect{x: 0, y: 0, width: 60, height: 3}
    [{block, ^area} | _] = PanelView.widgets(panel, area)

    assert Enum.any?(
             block.titles,
             &match?(%{content: " error: boom ", style: %Style{fg: :red}}, &1)
           )
  end

  test "keeps a multiline source error on one title row" do
    panel = Map.put(@panel, :source_status, "error: boom\nmore details")
    area = %ExRatatui.Layout.Rect{x: 0, y: 0, width: 60, height: 3}
    terminal = ExRatatui.init_test_terminal(60, 3)

    :ok = ExRatatui.draw(terminal, PanelView.widgets(panel, area))
    [title | _] = terminal |> ExRatatui.get_buffer_content() |> String.split("\n")
    assert title =~ "error: boom more details"
  end

  describe "chart fields" do
    @charts %{
      title: "Loop",
      updated_by: nil,
      fields: [
        %{label: "suite", type: "status", value: "ok"},
        %{label: "skipped", type: "table", columns: ["x"], value: nil},
        %{label: "cov", type: "gauge", value: 50},
        %{label: "latency", type: "sparkline", value: Enum.to_list(1..40)},
        %{
          label: "fails",
          type: "bar_chart",
          value: [%{"label" => "core", "value" => 4}, %{"label" => "tui", "value" => 2}]
        },
        %{label: "files", type: "table", columns: ["file", "result"], value: [["a.exs", "ok"]]}
      ]
    }

    defp draw(panel, width, height) do
      terminal = ExRatatui.init_test_terminal(width, height)
      area = %ExRatatui.Layout.Rect{x: 0, y: 0, width: width, height: height}
      :ok = ExRatatui.draw(terminal, PanelView.widgets(panel, area))
      terminal |> ExRatatui.get_buffer_content() |> String.split("\n")
    end

    test "each set chart takes its own rows below the inline row" do
      assert PanelView.height(@charts) == 2 + 1 + 1 + 1 + 2 + 2

      rows = draw(@charts, 40, PanelView.height(@charts))

      assert Enum.at(rows, 0) =~ ~r/^╭ Loop ─+╮$/u
      assert Enum.at(rows, 1) =~ ~r/^│suite ok · skipped - +│$/u
      assert Enum.at(rows, 2) =~ ~r/^│cov +50% /u
      assert Enum.at(rows, 3) =~ ~r/^│latency +[▁-█]+│$/u
      assert Enum.at(rows, 4) =~ ~r/^│fails +core 4█+│$/u
      assert Enum.at(rows, 5) =~ ~r/^│ +tui +2█+ +│$/u
      assert Enum.at(rows, 6) =~ ~r/^│files +file +result +│$/u
      assert Enum.at(rows, 7) =~ ~r/^│ +a\.exs +ok +│$/u
    end

    test "the sparkline keeps the newest points and a short area cuts rows from the bottom" do
      rows = draw(@charts, 40, 5)

      assert length(rows) == 5
      assert Enum.at(rows, 3) =~ "█│"
      assert Enum.at(rows, 4) =~ ~r/^╰─+╯$/u
    end

    test "a panel whose fields are all set charts has no inline row" do
      only = %{@charts | fields: [Enum.at(@charts.fields, 2)]}
      assert PanelView.height(only) == 3
      assert Enum.at(draw(only, 40, 3), 1) =~ "cov"
    end
  end
end
