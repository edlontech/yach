defmodule YachTui.CommandsTest do
  use ExUnit.Case, async: true

  alias YachTui.Commands

  test "parses slash commands by their first word" do
    assert Commands.parse("/quit") == {:command, :quit}
    assert Commands.parse("  /fork ") == {:command, :fork}
    assert Commands.parse("/new") == {:command, :new}
    assert Commands.parse("/resume") == {:command, :resume}
    assert Commands.parse("/model x") == {:unknown, "/model"}
  end

  test "parses /models" do
    assert Commands.parse("/models") == {:command, :models}
  end

  test "treats everything else as text" do
    assert Commands.parse("hello /new") == :text
    assert Commands.parse("") == :text
  end
end
