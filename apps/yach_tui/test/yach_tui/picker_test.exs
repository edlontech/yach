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

  test "an empty picker has no selected value" do
    assert Picker.selected_value(Picker.messages([])) == nil
    assert Picker.selected_value(Picker.sessions([])) == nil
  end
end
