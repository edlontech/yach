defmodule YachTui.CommandsTest do
  use ExUnit.Case, async: true

  alias YachTui.Commands

  test "parses slash commands by their first word" do
    assert Commands.parse("/quit") == {:command, :quit}
    assert Commands.parse("  /fork ") == {:command, :fork}
    assert Commands.parse("/new") == {:command, :new}
    assert Commands.parse("/resume") == {:command, :resume}
    assert Commands.parse("/model x") == {:runtime, "model", "x"}
  end

  test "parses /models" do
    assert Commands.parse("/models") == {:command, :models}
    assert Commands.parse("/models refresh") == {:command, :refresh_models}
  end

  test "parses /thinking" do
    assert Commands.parse("/thinking") == {:command, :thinking}
  end

  test "parses /settings with its trimmed arguments" do
    assert Commands.parse("/settings") == {:command, {:settings, ""}}

    assert Commands.parse("/settings  jobs.timeout 1h ") ==
             {:command, {:settings, "jobs.timeout 1h"}}
  end

  test "parses /panels" do
    assert Commands.parse("/panels") == {:command, :panels}
  end

  test "parses /diff" do
    assert Commands.parse("/diff") == {:command, :diff}
  end

  test "parses /help" do
    assert Commands.parse("/help") == {:command, :help}
  end

  test "forwards unknown slash words to the runtime with the raw remainder" do
    assert Commands.parse("/tools") == {:runtime, "tools", ""}
    assert Commands.parse("/tools  a   b ") == {:runtime, "tools", "a   b"}
    assert Commands.parse("/") == {:runtime, "", ""}
  end

  test "treats everything else as text" do
    assert Commands.parse("hello /new") == :text
    assert Commands.parse("") == :text
  end

  test "treats input starting with an absolute path as text" do
    assert Commands.parse("/Users/me/Library/Mobile Documents/notes.md read this") == :text
    assert Commands.parse("/tmp/file.txt") == :text
  end

  test "lists client-local commands with descriptions for /help" do
    assert [{"/new", "start a fresh session"} | _] = Commands.list()
    assert length(Commands.list()) == 17
    assert {"/help", "list commands"} in Commands.list()
  end

  test "/agents is a client command listed for /help" do
    assert Commands.parse("/agents") == {:command, :agents}
    assert {"/agents", "view or stop the team's agents (Ctrl-O)"} in Commands.list()
  end
end
