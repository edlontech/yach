defmodule YachTui.PickerTest do
  use ExUnit.Case, async: true

  alias YachTui.Picker

  test "sessions are labelled by short id, model and update time in input order" do
    sessions = [
      %{
        id: "abcdef1234",
        root_session_id: "r",
        model: "openai:m",
        updated_at: ~U[2026-10-06 18:05:00Z]
      },
      %{
        id: "0123456789",
        root_session_id: "r",
        model: "anthropic:h",
        updated_at: ~U[2026-10-05 09:00:00Z]
      }
    ]

    picker = Picker.sessions(sessions)
    assert picker.kind == :sessions
    assert picker.selected == 0

    assert picker.items == [
             {"abcdef12  openai:m  2026-10-06 18:05", "abcdef1234"},
             {"01234567  anthropic:h  2026-10-05 09:00", "0123456789"}
           ]
  end

  test "messages select the newest entry and movement clamps" do
    picker = Picker.messages([{"user  a", "1"}, {"assistant  b", "2"}, {"user  c", "3"}])
    assert picker.kind == :messages
    assert Picker.selected_value(picker) == "3"
    assert picker |> Picker.move(:down) |> Picker.selected_value() == "3"

    top = Enum.reduce(1..5, picker, fn _, p -> Picker.move(p, :up) end)
    assert Picker.selected_value(top) == "1"
  end

  test "models select the current model and show spec with name" do
    models = [%{spec: "openai:a", name: "A"}, %{spec: "anthropic:b", name: "B"}]
    picker = Picker.models(models, "anthropic:b")
    assert picker.kind == :models
    assert picker.items == [{"openai:a  A", "openai:a"}, {"anthropic:b  B", "anthropic:b"}]
    assert Picker.selected_value(picker) == "anthropic:b"
    assert Picker.selected_value(Picker.models(models, "gone:x")) == "openai:a"
  end

  test "typing filters labels case-insensitively and backspace widens again" do
    models = [%{spec: "openai:gpt", name: "GPT"}, %{spec: "anthropic:claude", name: "Claude"}]
    picker = Picker.models(models, "anthropic:claude")

    filtered = picker |> Picker.filter("G") |> Picker.filter("p")
    assert filtered.query == "Gp"
    assert filtered.items == [{"openai:gpt  GPT", "openai:gpt"}]
    assert Picker.selected_value(filtered) == "openai:gpt"

    none = Picker.filter(filtered, "z")
    assert none.items == []
    assert Picker.selected_value(none) == nil

    widened =
      none |> Picker.filter(:backspace) |> Picker.filter(:backspace) |> Picker.filter(:backspace)

    assert widened.query == ""
    assert widened.items == picker.items
  end

  test "mcp tools filter on their text and toggle in both lists" do
    tools = [
      %{name: "delete", description: "Deletes a doc", enabled: true},
      %{name: "search", description: "Searches docs", enabled: true}
    ]

    picker = Picker.mcp_tools("docs", tools)
    assert picker.kind == :mcp_tools
    assert picker.server == "docs"

    assert Enum.map(picker.items, &Picker.plain(elem(&1, 0))) == [
             "[x] delete  Deletes a doc",
             "[x] search  Searches docs"
           ]

    toggled = picker |> Picker.filter("sea") |> Picker.toggle_tool()
    assert [{label, %{name: "search", enabled: false}}] = toggled.items
    assert Picker.plain(label) == "[ ] search  Searches docs"
    assert Picker.plain(elem(Enum.at(toggled.all, 1), 0)) == "[ ] search  Searches docs"
    assert Picker.toggle_tool(Picker.mcp_tools("docs", [])).items == []
  end

  test "an empty picker has no selected value" do
    assert Picker.selected_value(Picker.messages([])) == nil
    assert Picker.selected_value(Picker.sessions([])) == nil
  end
end
