defmodule Yach.Tools.TodoTest do
  use ExUnit.Case, async: true

  alias Yach.Tools.Todo

  test "the spec requires an action" do
    spec = Todo.spec()
    assert spec.name == "todo"
    assert spec.parameters["required"] == ["action"]

    assert spec.parameters["properties"]["action"]["enum"] ==
             ~w(create update list get delete clear)
  end

  test "call forwards the arguments to the session server and returns its reply" do
    server =
      spawn_link(fn ->
        receive do
          {:"$gen_call", from, {:todo, %{"action" => "list"}}} ->
            GenServer.reply(from, {:ok, "no tasks"})
        end
      end)

    deadline = System.monotonic_time(:millisecond) + 1_000
    context = %{server: server, deadline_ms: deadline}
    assert Todo.call(%{"action" => "list"}, context) == {:ok, "no tasks"}
  end
end
