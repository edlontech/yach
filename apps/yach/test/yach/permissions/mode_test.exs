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

  test "the defaults.mode setting is the default, falling back to ask when unset" do
    Yach.SettingsHelper.put_settings([])
    assert Mode.default() == :ask
    Yach.Settings.set("defaults.mode", "auto")
    assert Mode.default() == :auto
  end
end
