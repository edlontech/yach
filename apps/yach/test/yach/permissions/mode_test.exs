defmodule Yach.Permissions.ModeTest do
  use ExUnit.Case, async: false
  alias Yach.Permissions.Mode

  test "parses modes explicitly and cycles them" do
    for {text, mode} <- [{nil, :ask}, {"ask", :ask}, {"auto", :auto}, {"yolo", :yolo}] do
      assert Mode.parse(text) == {:ok, mode}
    end

    assert Mode.parse("YOLO") == :error
    assert Mode.parse("x") == :error
    assert [:auto, :yolo, :ask] == Enum.map([:ask, :auto, :yolo], &Mode.next/1)
  end

  test "environment default falls back to ask for invalid input" do
    old = System.get_env("YACH_MODE")

    on_exit(fn ->
      if old, do: System.put_env("YACH_MODE", old), else: System.delete_env("YACH_MODE")
    end)

    System.put_env("YACH_MODE", "auto")
    assert Mode.default() == :auto
    System.put_env("YACH_MODE", "invalid")
    assert Mode.default() == :ask
  end
end
