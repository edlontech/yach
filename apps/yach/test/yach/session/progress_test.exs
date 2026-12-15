defmodule Yach.Session.ProgressTest do
  use ExUnit.Case, async: true

  alias Yach.Session.Progress

  test "only unchanged results count, regardless of parallel completion order or call IDs" do
    a = %{"tool_name" => "search", "tool_input" => %{"pattern" => "a"}, "tool_response" => "1"}
    b = %{"tool_name" => "search", "tool_input" => %{"pattern" => "b"}, "error" => "2"}

    {history, nil} = Progress.observe([], [a, b], "/project")
    {history, 1} = Progress.observe(history, [b, Map.put(a, "tool_use_id", "new")], "/project")
    assert {_, nil} = Progress.observe(history, [a, a, b], "/project")
    assert {_, nil} = Progress.observe(history, [%{a | "tool_response" => "3"}, b], "/project")
    assert {_, nil} = Progress.observe(history, [a, Map.put(a, "tool_response", "2")], "/project")
    success = b |> Map.delete("error") |> Map.put("tool_response", "2")
    assert {_, nil} = Progress.observe(history, [a, success], "/project")
  end

  test "a read of the same source returning the same evidence counts even with different ranges" do
    entry = %{"tool_name" => "read", "tool_input" => %{"path" => "a"}, "tool_response" => "ok"}
    {history, nil} = Progress.observe([], [entry], "/project")
    ranged = %{entry | "tool_input" => %{"path" => "/project/a", "limit" => 50}}
    assert {_, 1} = Progress.observe(history, [ranged], "/project")
    assert {_, nil} = Progress.observe(history, [entry], "/elsewhere")

    assert {_, nil} =
             Progress.observe(history, [%{entry | "tool_response" => "changed"}], "/project")
  end

  test "explicit job and agent waits break a cycle" do
    check = %{
      "tool_name" => "bash",
      "tool_input" => %{"command" => "mix test"},
      "tool_response" => "done"
    }

    {history, nil} = Progress.observe([], [check], "/project")

    for name <- ["jobs", "agents"] do
      wait = %{
        "tool_name" => name,
        "tool_input" => %{"action" => "wait"},
        "tool_response" => "running"
      }

      assert {[], nil} = Progress.observe(history, [wait, check], "/project")
    end
  end

  test "requires two complete cycles and looks back at most four batches per cycle" do
    for period <- 2..5 do
      cycle =
        for n <- 1..period,
            do: [
              %{
                "tool_name" => "bash",
                "tool_input" => %{"command" => "echo #{n}"},
                "tool_response" => "ok"
              }
            ]

      {signals, _} =
        Enum.map_reduce(cycle ++ cycle, [], fn batch, history ->
          {history, signal} = Progress.observe(history, batch, "/project")
          {signal, history}
        end)

      assert Enum.drop(signals, -1) == List.duplicate(nil, period * 2 - 1)
      assert List.last(signals) == if(period <= 4, do: period)
    end
  end
end
