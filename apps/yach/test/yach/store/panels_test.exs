defmodule Yach.Store.PanelsTest do
  use Yach.DataCase, async: false

  alias Yach.Store

  defp structure(name, title) do
    %{
      scope_key: "global",
      name: name,
      title: title,
      instruction: "",
      fields: [%{"name" => "x", "label" => "x", "type" => "text", "unit" => nil}]
    }
  end

  test "structure upsert replaces by scope and name and list filters by scope keys" do
    {:ok, _} = Store.upsert_panel_structure(structure("board", "Board"))
    {:ok, _} = Store.upsert_panel_structure(structure("board", "Board v2"))

    {:ok, _} =
      Store.upsert_panel_structure(%{structure("board", "Mine") | scope_key: "project:/p"})

    assert [%{name: "board", title: "Board v2", fields: [%{"name" => "x"}]}] =
             Store.list_panel_structures(["global"])

    assert length(Store.list_panel_structures(["global", "project:/p"])) == 2
    assert Store.list_panel_structures(["project:/other"]) == []
  end

  test "optional source and actions are stored and cleared when omitted on replacement" do
    attrs = structure("board", "Board")
    source = %{"tool" => "test_status", "arguments" => %{}, "interval" => 30}

    actions = [
      %{"name" => "refresh", "label" => "Refresh", "tool" => "test_status", "arguments" => %{}}
    ]

    assert {:ok, _} =
             Store.upsert_panel_structure(Map.merge(attrs, %{source: source, actions: actions}))

    assert [%{source: ^source, actions: ^actions}] = Store.list_panel_structures(["global"])

    assert {:ok, _} = Store.upsert_panel_structure(attrs)
    assert [%{source: nil, actions: nil}] = Store.list_panel_structures(["global"])
  end

  test "session panels list in position order, upsert replaces and delete removes" do
    row = fn name, position, values ->
      %{
        session_id: "s1",
        name: name,
        position: position,
        structure: %{"name" => name},
        values: values,
        updated_by: nil
      }
    end

    {:ok, _} = Store.upsert_session_panel(row.("second", 2, %{}))
    {:ok, _} = Store.upsert_session_panel(row.("first", 1, %{}))
    {:ok, _} = Store.upsert_session_panel(%{row.("first", 1, %{"x" => "y"}) | updated_by: "root"})
    {:ok, _} = Store.upsert_session_panel(%{row.("other", 1, %{}) | session_id: "s2"})

    assert [%{name: "first", values: %{"x" => "y"}, updated_by: "root"}, %{name: "second"}] =
             Store.list_session_panels("s1")

    assert Store.delete_session_panel("s1", "first") == :ok
    assert Store.delete_session_panel("s1", "first") == :ok
    assert [%{name: "second"}] = Store.list_session_panels("s1")
  end
end
