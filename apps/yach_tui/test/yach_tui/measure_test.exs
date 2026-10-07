defmodule YachTui.MeasureTest do
  use ExUnit.Case, async: true

  alias ExRatatui.Widgets.Markdown
  alias ExRatatui.Widgets.Paragraph
  alias YachTui.Measure

  test "counts rendered rows up to the last non-blank one" do
    assert Measure.height(%Paragraph{text: "one line"}, 40) == 1
    assert Measure.height(%Paragraph{text: "a\nb\n\nc"}, 40) == 4
    assert Measure.height(%Paragraph{text: ""}, 40) == 1
  end

  test "counts wrapped rows" do
    text = String.duplicate("word ", 10)
    assert Measure.height(%Paragraph{text: text, wrap: true}, 20) == 3
  end

  test "grows past the initial buffer for tall content" do
    text = Enum.map_join(1..100, "\n", &"line #{&1}")
    assert Measure.height(%Paragraph{text: text}, 20) == 100
    list = Enum.map_join(1..100, "\n", &"- item #{&1}")
    assert Measure.height(%Markdown{content: list}, 20) == 100
  end
end
