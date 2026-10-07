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

  test "queues prompts during a turn and starts them in order" do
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

    assert_turns_finished(3)

    assert user_messages(id) == ["wait", "one", "two"]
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

  defp start_session do
    {:ok, id} = Sessions.start(model: "fake:m")
    on_exit(fn -> Sessions.stop(id) end)
    Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)
    id
  end

  defp response(model, messages, text) do
    assistant = %Sycophant.Message{role: :assistant, content: text}

    {:ok,
     %Sycophant.Response{
       model: model,
       text: text,
       tool_calls: [],
       finish_reason: :stop,
       usage: %Sycophant.Usage{input_tokens: 1, output_tokens: 1},
       context: %Sycophant.Context{messages: messages ++ [assistant]}
     }}
  end
end
