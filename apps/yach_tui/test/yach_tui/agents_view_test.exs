defmodule YachTui.AgentsViewTest do
  use ExUnit.Case, async: true

  alias ExRatatui.Layout.Rect
  alias Sycophant.Message
  alias YachTui.AgentsView

  @area %Rect{x: 0, y: 0, width: 120, height: 40}

  defp loaded(handle, id, status \\ :idle) do
    %{
      member: %{handle: handle, session_id: id, color: nil, status: status},
      status: status,
      history: [%Yach.Store.Message{id: "#{id}-u1", message: Message.user("task for #{handle}")}],
      textarea: ExRatatui.textarea_new()
    }
  end

  defp event(id, type, data), do: %Yach.Event{session_id: id, type: type, data: data}

  describe "rects/2" do
    test "one tile fills the area, two sit side by side" do
      assert AgentsView.rects(1, @area) == [@area]

      assert AgentsView.rects(2, @area) == [
               %Rect{x: 0, y: 0, width: 60, height: 40},
               %Rect{x: 60, y: 0, width: 60, height: 40}
             ]
    end

    test "three tiles make two rows, the short last row spreading across the width" do
      assert AgentsView.rects(3, @area) == [
               %Rect{x: 0, y: 0, width: 60, height: 20},
               %Rect{x: 60, y: 0, width: 60, height: 20},
               %Rect{x: 0, y: 20, width: 120, height: 20}
             ]
    end

    test "five tiles use three columns" do
      rects = AgentsView.rects(5, @area)
      assert length(rects) == 5
      assert Enum.map(Enum.take(rects, 3), & &1.width) == [40, 40, 40]
      assert Enum.map(Enum.drop(rects, 3), & &1.width) == [60, 60]
    end
  end

  test "added tiles load their history sized to their slot" do
    view =
      AgentsView.add(AgentsView.new(true), [loaded("eng-1", "m1"), loaded("eng-2", "m2")], @area)

    assert [%{handle: "eng-1"} = first, %{handle: "eng-2"}] = view.tiles
    assert [%{kind: :user, text: "task for eng-1"}] = first.transcript.entries
    assert {first.transcript.width, first.transcript.viewport} == {60 - 2, 40 - 2 - 3}
  end

  test "an event updates only its own tile" do
    view =
      AgentsView.add(AgentsView.new(true), [loaded("eng-1", "m1"), loaded("eng-2", "m2")], @area)

    view =
      view
      |> AgentsView.apply_event(event("m2", :status_changed, %{status: :generating}), false)
      |> AgentsView.apply_event(event("m2", :text_delta, %{text: "working"}), true)
      |> AgentsView.apply_event(event("other", :text_delta, %{text: "ignored"}), true)

    [one, two] = view.tiles
    assert {one.status, two.status} == {:idle, :generating}
    assert length(one.transcript.entries) == 1
    assert [_, %{kind: :assistant, text: "working"}] = two.transcript.entries
  end

  test "focus cycles both ways and survives removing tiles" do
    view = AgentsView.add(AgentsView.new(true), [loaded("a", "m1"), loaded("b", "m2")], @area)
    assert AgentsView.focused(view).handle == "a"
    assert AgentsView.focused(AgentsView.cycle(view, 1)).handle == "b"
    assert AgentsView.focused(AgentsView.cycle(view, -1)).handle == "b"

    view = view |> AgentsView.cycle(1) |> AgentsView.remove(["m2"])
    assert AgentsView.focused(view).handle == "a"
  end
end
