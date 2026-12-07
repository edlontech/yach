defmodule Yach.CommandsTest do
  use ExUnit.Case, async: true

  alias Yach.Command.Entry
  alias Yach.Command.Registry

  test "discovers every built-in command module in the application" do
    assert Yach.Commands.builtins() == [
             Yach.Commands.A2A,
             Yach.Commands.Agent,
             Yach.Commands.Codemode,
             Yach.Commands.Compact,
             Yach.Commands.Effort,
             Yach.Commands.MCP,
             Yach.Commands.Mode,
             Yach.Commands.Plugins,
             Yach.Commands.Skill,
             Yach.Commands.Team,
             Yach.Commands.Tools
           ]
  end

  test "built-ins are registered at application start" do
    assert {:ok, %Entry{dispatch: {Yach.Commands.Tools, :call, []}}} = Registry.lookup("tools")
  end
end
