defmodule Yach.Session.QueueTest do
  use Yach.DataCase

  alias Yach.Error.Invalid.SessionBusy
  alias Yach.Session
  alias Yach.Sessions

  setup do
    Mimic.set_mimic_global()
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, opts ->
      text = List.last(messages).content

      if String.starts_with?(text, "wait") do
        send(owner, {:blocked, self(), opts[:stream]})
        receive do: (:go -> :ok)
      end

      response(model, messages, "re: " <> text)
    end)

    :ok
  end

  test "queues prompts during a turn and delivers them in order in the next turn" do
    id = start_session()
    worker = block(id)

    assert {:queued, first} = Session.prompt(id, "one")
    assert_receive %Yach.Event{type: :prompt_queued, data: %{prompt_id: ^first, text: "one"}}
    assert {:queued, second} = Session.prompt(id, "two")

    assert Session.queue(id) == [
             %{prompt_id: first, text: "one"},
             %{prompt_id: second, text: "two"}
           ]

    send(worker, :go)

    assert_receive %Yach.Event{
      type: :prompt_dequeued,
      data: %{prompt_id: ^first, reason: :started}
    }

    assert_receive %Yach.Event{
                     type: :prompt_dequeued,
                     data: %{prompt_id: ^second, reason: :started}
                   },
                   1_000

    assert_turns_finished(2)
    refute_receive %Yach.Event{type: :turn_finished}, 300

    assert user_messages(id) == ["wait", "one", "two"]
    assert Session.queue(id) == []
  end

  @tag :tmp_dir
  test "a prompt sent while a tool runs joins the turn before its next model request", %{
    tmp_dir: cwd
  } do
    owner = self()

    call = %Sycophant.ToolCall{
      id: "blocked",
      name: "bash",
      arguments: %{"command" => "while [ ! -f release ]; do sleep 0.02; done"}
    }

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      send(owner, {:request, messages})
      calls = if List.last(messages).content == "go", do: [call], else: []
      response(model, messages, "ok", calls)
    end)

    id = start_session(cwd: cwd)
    assert :ok = Session.prompt(id, "go")
    assert_receive %Yach.Event{type: :turn_started, data: %{turn_id: turn}}
    assert_receive {:request, _}
    assert_receive %Yach.Event{type: :tool_call_started}
    assert {:queued, steer} = Session.prompt(id, "steer")
    File.write!(Path.join(cwd, "release"), "go")

    assert_receive %Yach.Event{
      type: :prompt_dequeued,
      data: %{prompt_id: ^steer, reason: :started}
    }

    assert_receive {:request, messages}

    assert [%{role: :tool_result, tool_call_id: "blocked"}, %{role: :user, content: "steer"}] =
             Enum.take(messages, -2)

    assert_receive %Yach.Event{type: :turn_finished, data: %{turn_id: ^turn}}, 1_000
    refute_receive %Yach.Event{type: :turn_started}, 300
    assert user_messages(id) == ["go", "steer"]
    assert Session.queue(id) == []
  end

  test "rejects prompts beyond the queue limit" do
    id = start_session()
    worker = block(id)

    for n <- 1..8, do: assert({:queued, _} = Session.prompt(id, "p#{n}"))
    assert {:error, %SessionBusy{}} = Session.prompt(id, "p9")

    for _ <- 1..8, do: :ok = Session.dequeue(id, Enum.at(Session.queue(id), 0).prompt_id)
    send(worker, :go)
    assert_turns_finished(1)
  end

  test "dequeue removes a prompt before it starts" do
    id = start_session()
    worker = block(id)
    assert {:queued, removed} = Session.prompt(id, "drop me")
    assert {:queued, kept} = Session.prompt(id, "keep me")

    assert :ok = Session.dequeue(id, removed)

    assert_receive %Yach.Event{
      type: :prompt_dequeued,
      data: %{prompt_id: ^removed, reason: :removed}
    }

    assert Session.queue(id) == [%{prompt_id: kept, text: "keep me"}]

    send(worker, :go)
    assert_turns_finished(2)
    assert user_messages(id) == ["wait", "keep me"]
  end

  test "cancel keeps the queue and the next prompt starts after the cancelled turn" do
    id = start_session()
    _worker = block(id)
    assert {:queued, next} = Session.prompt(id, "after cancel")

    assert :ok = Session.cancel(id)
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :cancelled}}, 1_000

    assert_receive %Yach.Event{
      type: :prompt_dequeued,
      data: %{prompt_id: ^next, reason: :started}
    }

    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000

    assert user_messages(id) == ["wait", "after cancel"]
  end

  test "drops chunks from a cancelled request once the next queued turn runs" do
    id = start_session()
    assert :ok = Session.prompt(id, "wait")
    assert_receive {:blocked, _worker, stale_stream}
    assert {:queued, _} = Session.prompt(id, "wait again")

    assert :ok = Session.cancel(id)
    assert_receive {:blocked, worker, _stream}, 1_000

    stale_stream.(%Sycophant.StreamChunk{type: :text_delta, data: "stale"})
    send(worker, :go)

    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
    refute_received %Yach.Event{type: :text_delta, data: %{text: "stale"}}
  end

  defp block(id) do
    assert :ok = Session.prompt(id, "wait")
    assert_receive {:blocked, worker, _stream}
    worker
  end

  defp assert_turns_finished(0), do: :ok

  defp assert_turns_finished(n) do
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
    assert_turns_finished(n - 1)
  end

  defp user_messages(id) do
    for %{message: %{role: :user, content: text}} <- Session.history(id), do: text
  end

  defp start_session(opts \\ []) do
    {:ok, id} = Sessions.start([model: "fake:m"] ++ opts)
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
