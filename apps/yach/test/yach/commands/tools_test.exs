defmodule Yach.Commands.ToolsTest do
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Sessions

  test "/tools shows every registered tool as a sorted name: description line" do
    {:ok, id} = Sessions.start(model: "fake:m")
    on_exit(fn -> Sessions.stop(id) end)
    :ok = Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)

    assert :ok = Session.command(id, "tools", "")
    assert_receive %Yach.Event{type: :ui_notify, data: %{text: text}}
    assert_receive %Yach.Event{type: :command_finished, data: %{name: "tools", result: :ok}}

    expected =
      Yach.Tools.builtins()
      |> Enum.map(& &1.spec())
      |> Enum.sort_by(& &1.name)
      |> Enum.map(&"#{&1.name}: #{&1.description}")

    assert String.split(text, "\n") == expected

    assert Enum.map(expected, &hd(String.split(&1, ":"))) ==
             [
               "agents",
               "ask_user_question",
               "bash",
               "compact",
               "edit",
               "jobs",
               "memory",
               "panel",
               "read",
               "search",
               "skill",
               "todo",
               "write"
             ]
  end
end
