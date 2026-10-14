defmodule Yach.UISegmentTest do
  use ExUnit.Case, async: true

  test "bad keys and options are refused before any call" do
    ctx = %{server: self()}

    for {key, text, opts} <- [
          {"k", "t", color: :pink},
          {"k", "t", align: :center},
          {"k", "t", priority: 1.5},
          {"k", "t", width: 3},
          {:k, "t", []},
          {"k", 1, []}
        ] do
      assert_raise ArgumentError, fn -> Yach.UI.segment(ctx, key, text, opts) end
    end

    refute_received _
  end

  test "segment without a session server is a no-op" do
    assert Yach.UI.segment(%{}, "k", "t", color: :green, align: :right, priority: 3) == :ok
    assert Yach.UI.segment(%{}, "k", nil) == :ok
  end
end
