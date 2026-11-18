defmodule YachTui.StatusLineTest do
  use ExUnit.Case, async: true

  alias YachTui.Model
  alias YachTui.StatusLine
  alias YachTui.Transcript

  defp item(text, priority, align \\ :left),
    do: %{text: text, style: %ExRatatui.Style{}, align: align, priority: priority}

  describe "fit/2" do
    test "keeps everything that fits, counting separators and the gap between sides" do
      items = [item("aaaa", 1), item("bb", 2), item("cc", 3, :right)]
      # "aaaa │ bb" is 9 columns, the gap 1 and "cc" 2
      assert StatusLine.fit(items, 12) == items
      assert StatusLine.fit(items, 11) == [item("bb", 2), item("cc", 3, :right)]
    end

    test "drops the lowest priority first and, on a tie, the later item" do
      items = [item("a", 5), item("b", 1), item("c", 1), item("d", 9)]
      assert StatusLine.fit(items, 9) == [item("a", 5), item("b", 1), item("d", 9)]
      assert StatusLine.fit(items, 5) == [item("a", 5), item("d", 9)]
    end

    test "never drops pinned items, even when they alone do not fit" do
      items = [item("pinned text", :pinned), item("x", 100)]
      assert StatusLine.fit(items, 5) == [item("pinned text", :pinned)]
    end
  end

  describe "items/1" do
    setup do
      m = %Model{
        session_id: "abcdef1234567",
        model_name: "fake:m",
        transcript: %Transcript{},
        segments: %{
          {"b", "k"} => %{text: "B", color: :green, align: :right, priority: 3},
          {"a", "z"} => %{text: "A", color: nil, align: :left, priority: 0}
        }
      }

      %{m: m}
    end

    test "core items come first, then plugin segments by source and key", %{m: m} do
      assert Enum.map(StatusLine.items(m), & &1.text) == [
               "fake:m",
               "idle",
               "abcdef12",
               "ask",
               "A",
               "B"
             ]

      assert %{align: :right, priority: 3, style: %{fg: :green}} =
               List.last(StatusLine.items(m))
    end

    test "usage items are right-aligned and shown once known", %{m: m} do
      usage = %YachTui.Usage{
        cost: 0.01234,
        cache_read: 900,
        prompt: 1000,
        context: 170_000,
        window: 200_000
      }

      items = StatusLine.items(%{m | usage: usage})

      assert [
               %{text: "ctx 170k/200k 85%", align: :right, priority: 90, style: %{fg: :yellow}},
               %{text: "$0.0123", align: :right, priority: 80},
               %{text: "cache 90%", align: :right, priority: 70}
             ] = Enum.filter(items, &(&1.align == :right and &1.priority in [70, 80, 90]))

      usage = %YachTui.Usage{cost: 12.5, context: 900}

      assert [%{text: "ctx 900", style: %{fg: nil}}, %{text: "$12.50"}, %{text: "B"}] =
               Enum.filter(StatusLine.items(%{m | usage: usage}), &(&1.align == :right))
    end

    test "plan limits show the 5-hour and weekly windows, yellow from 80%", %{m: m} do
      text = fn limits ->
        StatusLine.items(%{m | usage: %YachTui.Usage{limits: limits}})
        |> Enum.find(&(&1.priority == 75))
      end

      assert %{text: "5h 34% · wk 12%", align: :right, style: %{fg: nil}} =
               text.(%{"5h" => 34, "7d" => 12})

      assert %{text: "wk 85%", style: %{fg: :yellow}} = text.(%{"7d" => 85})
      assert text.(nil) == nil
    end

    test "thinking hidden and the notice appear only when set", %{m: m} do
      m = %{m | notice: "queue full", transcript: Transcript.set_reasoning(m.transcript, false)}

      assert ["fake:m", "idle", "abcdef12", "thinking hidden", "queue full" | _] =
               Enum.map(StatusLine.items(m), & &1.text)
    end
  end
end
