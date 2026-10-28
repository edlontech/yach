defmodule Yach.TodoTest do
  use ExUnit.Case, async: true

  alias Sycophant.Message
  alias Yach.Store.Message, as: Row
  alias Yach.Todo

  defp run(todo, args) do
    {:ok, todo, _text} = Todo.apply(todo, args)
    todo
  end

  defp list(todo, args \\ %{}) do
    {:ok, ^todo, text} = Todo.apply(todo, Map.put(args, "action", "list"))
    text
  end

  defp with_tasks(subjects) do
    Enum.reduce(subjects, Todo.new(), &run(&2, %{"action" => "create", "subject" => &1}))
  end

  test "create assigns sequential ids and list shows each task" do
    assert {:ok, todo, "#1 created"} =
             Todo.apply(Todo.new(), %{"action" => "create", "subject" => "Read config"})

    assert {:ok, todo, "#2 created"} =
             Todo.apply(todo, %{"action" => "create", "subject" => "Write tests"})

    assert list(todo) == "#1 [ ] Read config\n#2 [ ] Write tests"
    assert list(Todo.new()) == "no tasks"
  end

  test "update reports status changes, merges metadata and delete tombstones" do
    todo = with_tasks(["a"])

    assert {:ok, todo, "#1 updated (pending → in_progress)"} =
             Todo.apply(todo, %{
               "action" => "update",
               "id" => 1,
               "status" => "in_progress",
               "metadata" => %{"k" => 1, "gone" => 2}
             })

    assert {:ok, todo, "#1 updated"} =
             Todo.apply(todo, %{
               "action" => "update",
               "id" => 1,
               "subject" => "b",
               "description" => "why",
               "metadata" => %{"gone" => nil}
             })

    assert {:ok, ^todo, "#1 [>] b\ndescription: why\nmetadata: {\"k\":1}"} =
             Todo.apply(todo, %{"action" => "get", "id" => 1})

    assert {:ok, todo, "#1 deleted"} = Todo.apply(todo, %{"action" => "delete", "id" => 1})
    assert list(todo) == "no tasks"
    assert list(todo, %{"includeDeleted" => true}) == "#1 [-] b"
  end

  test "list filters by status" do
    todo =
      with_tasks(["a", "b"]) |> run(%{"action" => "update", "id" => 2, "status" => "completed"})

    assert list(todo, %{"status" => "completed"}) == "#2 [x] b"
    assert list(todo, %{"status" => "pending"}) == "#1 [ ] a"
  end

  test "clear keeps ids increasing" do
    todo = with_tasks(["a", "b"])
    assert {:ok, todo, "cleared"} = Todo.apply(todo, %{"action" => "clear"})
    assert list(todo) == "no tasks"

    assert {:ok, _todo, "#3 created"} =
             Todo.apply(todo, %{"action" => "create", "subject" => "c"})
  end

  test "open blockers are shown until completed or deleted" do
    todo =
      with_tasks(["a", "b"])
      |> run(%{"action" => "create", "subject" => "c", "blockedBy" => [1, 2]})

    assert list(todo) =~ "#3 [ ] c (blocked by #1, #2)"
    todo = run(todo, %{"action" => "update", "id" => 1, "status" => "completed"})
    todo = run(todo, %{"action" => "delete", "id" => 2})
    assert list(todo) == "#1 [x] a\n#3 [ ] c"

    todo = run(todo, %{"action" => "update", "id" => 3, "removeBlockedBy" => [1, 2]})
    assert {:ok, _todo, "#3 [ ] c"} = Todo.apply(todo, %{"action" => "get", "id" => 3})
  end

  test "self blocks and dependency cycles are rejected" do
    todo =
      with_tasks(["a", "b", "c"])
      |> run(%{"action" => "update", "id" => 2, "addBlockedBy" => [1]})
      |> run(%{"action" => "update", "id" => 3, "addBlockedBy" => [2]})

    for {id, add} <- [{1, [1]}, {2, [9]}, {1, [2]}, {1, [3]}] do
      assert {:error, _message} =
               Todo.apply(todo, %{"action" => "update", "id" => id, "addBlockedBy" => add}),
             "#{id} <- #{inspect(add)}"
    end
  end

  test "render lists live tasks only" do
    assert Todo.render(Todo.new()) == ""
    todo = with_tasks(["a", "b"]) |> run(%{"action" => "delete", "id" => 1})
    assert Todo.render(todo) == "#2 [ ] b"
    assert Todo.render(run(todo, %{"action" => "delete", "id" => 2})) == ""
  end

  test "widget lines show progress, active work, then unblocked pending, in five rows" do
    assert Todo.widget_lines(Todo.new()) == nil
    assert Todo.widget_lines(with_tasks(["a"]) |> run(%{"action" => "delete", "id" => 1})) == nil

    todo =
      with_tasks(["p1", "p2", "done", "work", "p3", "p4", "p5"])
      |> run(%{"action" => "update", "id" => 3, "status" => "completed"})
      |> run(%{
        "action" => "update",
        "id" => 4,
        "status" => "in_progress",
        "activeForm" => "working"
      })
      |> run(%{"action" => "update", "id" => 2, "addBlockedBy" => [1]})

    assert Todo.widget_lines(todo) == [
             "tasks 1/7 done",
             "\u25B8 #4 working",
             "\u25CB #1 p1",
             "\u25CB #5 p3",
             "\u25CB #6 p4"
           ]
  end

  test "widget lines show completed tasks after the pending ones" do
    todo =
      with_tasks(["a", "b", "c"])
      |> run(%{"action" => "update", "id" => 1, "status" => "completed"})

    assert Todo.widget_lines(todo) == [
             "tasks 1/3 done",
             "\u25CB #2 b",
             "\u25CB #3 c",
             "\u2713 #1 a"
           ]
  end

  test "from_history takes the last snapshot on the branch" do
    first = with_tasks(["a"])
    second = with_tasks(["a", "b"])

    row = fn todo ->
      message = Message.user("x")
      metadata = if todo, do: Map.put(message.metadata, "todo", todo), else: message.metadata
      %Row{message: %{message | metadata: metadata}}
    end

    assert Todo.from_history([]) == Todo.new()
    assert Todo.from_history([row.(nil)]) == Todo.new()
    assert Todo.from_history([row.(first), row.(second), row.(nil)]) == second
  end

  test "bad arguments return an error and leave the state unchanged" do
    todo = with_tasks(["a"])

    for args <- [
          %{"action" => "create", "subject" => ""},
          %{"action" => "create"},
          %{"action" => "create", "subject" => "b", "description" => 3},
          %{"action" => "create", "subject" => "b", "blockedBy" => ["1"]},
          %{"action" => "create", "subject" => "b", "blockedBy" => [9]},
          %{"action" => "create", "subject" => "b", "metadata" => "x"},
          %{"action" => "update", "id" => 9, "subject" => "x"},
          %{"action" => "update", "id" => "1", "subject" => "x"},
          %{"action" => "update", "id" => 1},
          %{"action" => "update", "id" => 1, "status" => "done"},
          %{"action" => "get", "id" => 9},
          %{"action" => "delete"},
          %{"action" => "list", "status" => "done"},
          %{"action" => "rename"},
          %{}
        ] do
      assert {:error, message} = Todo.apply(todo, args), inspect(args)
      assert is_binary(message)
    end
  end
end
