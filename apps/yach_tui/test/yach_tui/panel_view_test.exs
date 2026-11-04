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

  test "renders every field type, units and unset fields on one line" do
    line = PanelView.line(@panel, 120)

    assert text(line) ==
             "Test board  suite ok · failures 0 · cov 82.5% · progress ▰▰▰▱ 12/16 · failing (2) · note -"

    assert {"Test board", %Style{modifiers: [:bold]}} = hd(spans(line))
    assert {"ok", %Style{fg: :green}} in spans(line)

    for {status, style} <- [
          {"warn", %Style{fg: :yellow}},
          {"fail", %Style{fg: :red}},
          {"pending", %Style{modifiers: [:dim]}}
        ] do
      one = %{@panel | fields: [%{label: "s", type: "status", value: status}]}
      assert {status, style} in spans(PanelView.line(one, 80))
    end
  end

  test "progress with total 0 renders an empty bar and 0/0" do
    one = %{
      @panel
      | fields: [%{label: "p", type: "progress", value: %{"current" => 0, "total" => 0}}]
    }

    assert text(PanelView.line(one, 80)) == "Test board  p ▱▱▱▱ 0/0"
  end

  test "a zero-width area yields only the ellipsis" do
    assert text(PanelView.line(@panel, 0)) == "…"
  end

  test "a long panel line is cut to the width with an ellipsis" do
    line = PanelView.line(@panel, 30)
    assert String.length(text(line)) <= 30
    assert String.ends_with?(text(line), "…")
    assert text(PanelView.line(@panel, 200)) == text(PanelView.line(@panel, 120))
  end
end
