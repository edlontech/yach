defmodule YachTui.ReservedNamesTest do
  use ExUnit.Case, async: true

  test "the runtime reserves exactly the TUI's client-local command words" do
    local = Enum.map(YachTui.Commands.list(), fn {"/" <> word, _description} -> word end)
    assert local == Yach.Command.Registry.reserved()
  end
end
