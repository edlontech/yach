defmodule Yach.LiveCaseTest do
  use Yach.DataCase

  test "collects one finished turn without a live provider" do
    Mimic.set_mimic_global()

    Mimic.expect(Sycophant, :generate_text, fn model, messages, opts ->
      opts[:stream].(%Sycophant.StreamChunk{type: :text_delta, data: "hello"})
      assistant = Sycophant.Message.assistant("hello")

      {:ok,
       %Sycophant.Response{
         model: model,
         text: "hello",
         finish_reason: :stop,
         context: %Sycophant.Context{messages: messages ++ [assistant]}
       }}
    end)

    {:ok, id} = Yach.Sessions.start(model: "fake:m")
    on_exit(fn -> Yach.Sessions.stop(id) end)

    events = Yach.LiveCase.run_turn(id, "hi")
    assert hd(events).type == :turn_started
    assert Enum.any?(events, &(&1.type == :text_delta))
    assert List.last(events).data.outcome == :completed
    assert Registry.lookup(Yach.PubSub, "session:" <> id) == []
  end
end
