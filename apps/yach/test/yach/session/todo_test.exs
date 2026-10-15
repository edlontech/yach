defmodule Yach.Session.TodoTest do
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Sessions

  setup do
    Mimic.set_mimic_global()
    :ok
  end

  test "parallel todo calls in one message get distinct ids and survive a restart" do
    calls =
      for subject <- ["a", "b"] do
        %Sycophant.ToolCall{
          id: "create-" <> subject,
          name: "todo",
          arguments: %{"action" => "create", "subject" => subject}
        }
      end

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      if List.last(messages).role == :user,
        do: response(model, messages, nil, calls),
        else: response(model, messages, "done")
    end)

    id = start_session()
    assert :ok = Session.prompt(id, "plan")

    results =
      for _call <- calls do
        assert_receive %Yach.Event{type: :tool_call_finished, data: %{result: {:ok, text}}}, 1_000
        text
      end

    assert Enum.sort(results) == ["#1 created", "#2 created"]
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
    assert {:ok, list} = todo(id, %{"action" => "list"})
    assert list in ["#1 [ ] a\n#2 [ ] b", "#1 [ ] b\n#2 [ ] a"]

    Process.exit(Yach.Session.Registry.whereis({:server, id}), :kill)
    assert_receive %Yach.Event{type: :session_started, data: %{recovered: true}}, 1_000
    assert todo(id, %{"action" => "list"}) == {:ok, list}
  end

  test "a change rides on the next persisted row, so restart and fork see it per branch" do
    stub_replies()
    id = start_session()

    assert {:ok, "#1 created"} = todo(id, %{"action" => "create", "subject" => "a"})
    assert :ok = Session.prompt(id, "one")
    assert_receive %Yach.Event{type: :turn_finished}, 1_000
    assert {:ok, "#2 created"} = todo(id, %{"action" => "create", "subject" => "b"})
    assert :ok = Session.prompt(id, "two")
    assert_receive %Yach.Event{type: :turn_finished}, 1_000

    snapshots = for row <- Session.history(id), do: row.message.metadata["todo"]
    assert [%{"next_id" => 2}, nil, %{"next_id" => 3}, nil] = snapshots

    Process.exit(Yach.Session.Registry.whereis({:server, id}), :kill)
    assert_receive %Yach.Event{type: :session_started, data: %{recovered: true}}, 1_000
    assert todo(id, %{"action" => "list"}) == {:ok, "#1 [ ] a\n#2 [ ] b"}

    reply_to_one = Enum.at(Session.history(id), 1)
    assert {:ok, fork} = Sessions.fork(id, reply_to_one.id)
    on_exit(fn -> Sessions.stop(fork) end)
    assert todo(fork, %{"action" => "list"}) == {:ok, "#1 [ ] a"}
  end

  test "changes drive the core/todo widget; failures change nothing" do
    stub_replies()
    id = start_session()

    assert {:error, _message} = todo(id, %{"action" => "update", "id" => 1, "subject" => "x"})
    refute_received %Yach.Event{type: :ui_widget}
    assert Session.widgets(id) == %{}

    assert {:ok, _text} = todo(id, %{"action" => "create", "subject" => "a"})

    assert_receive %Yach.Event{
      type: :ui_widget,
      data: %{source: "core", key: "todo", lines: ["tasks 0/1 done", "\u25CB #1 a"] = lines}
    }

    assert Session.widgets(id) == %{{"core", "todo"} => lines}

    assert {:ok, _text} = todo(id, %{"action" => "list"})
    refute_received %Yach.Event{type: :ui_widget}

    assert {:ok, "cleared"} = todo(id, %{"action" => "clear"})
    assert_receive %Yach.Event{type: :ui_widget, data: %{key: "todo", lines: nil}}
    assert Session.widgets(id) == %{}
  end

  test "the todo tool is a registered built-in" do
    assert Yach.Tools.Todo in Yach.Tools.builtins()
  end

  defp todo(id, args) do
    GenServer.call(Yach.Session.Registry.whereis({:server, id}), {:todo, args})
  end

  defp stub_replies do
    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      response(model, messages, "ok")
    end)
  end

  defp start_session do
    {:ok, id} = Sessions.start(model: "fake:m")
    on_exit(fn -> Sessions.stop(id) end)
    Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)
    id
  end

  defp response(model, messages, text, calls \\ []) do
    assistant = %Sycophant.Message{role: :assistant, content: text, tool_calls: calls}

    {:ok,
     %Sycophant.Response{
       model: model,
       text: text,
       tool_calls: calls,
       finish_reason: if(calls == [], do: :stop, else: :tool_use),
       usage: %Sycophant.Usage{input_tokens: 1, output_tokens: 1},
       context: %Sycophant.Context{messages: messages ++ [assistant]}
     }}
  end
end
