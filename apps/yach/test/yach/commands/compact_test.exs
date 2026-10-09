defmodule Yach.Commands.CompactTest do
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Sessions

  setup do
    Mimic.set_mimic_global()
    :ok
  end

  test "/compact summarizes history and trims optional instructions" do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn _model, messages, _opts ->
      send(owner, {:request, messages})
      response(messages)
    end)

    for args <- ["", "  focus on X  "] do
      id = start_session()
      assert :ok = Session.prompt(id, "hello")
      assert_receive %Yach.Event{type: :turn_finished}, 1_000
      assert_receive {:request, _turn}
      assert :ok = Session.command(id, "compact", args)

      assert_receive %Yach.Event{type: :command_finished, data: %{name: "compact", result: :ok}},
                     1_000

      assert_receive %Yach.Event{
                       type: :compaction_finished,
                       data: %{reason: :manual, outcome: :ok}
                     },
                     1_000

      assert_receive {:request, messages}
      instruction = List.last(messages).content
      assert instruction =~ "Write a markdown summary"
      refute instruction =~ "  focus on X  "
      if args != "", do: assert(instruction =~ "focus on X")
      assert :idle = Session.status(id)
    end
  end

  test "/compact reports empty history and busy errors through command_finished" do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn _model, messages, _opts ->
      send(owner, {:blocked, self()})
      receive do: (:go -> response(messages))
    end)

    id = start_session()
    assert :ok = Session.command(id, "compact", "")

    assert_receive %Yach.Event{
                     type: :command_finished,
                     data: %{
                       name: "compact",
                       result: {:error, %Yach.Error.Invalid.NothingToCompact{}}
                     }
                   },
                   1_000

    assert :ok = Session.prompt(id, "hello")
    assert_receive {:blocked, worker}, 1_000
    assert :ok = Session.command(id, "compact", "")

    assert_receive %Yach.Event{
                     type: :command_finished,
                     data: %{name: "compact", result: {:error, %Yach.Error.Invalid.SessionBusy{}}}
                   },
                   1_000

    assert :generating = Session.status(id)
    refute_received %Yach.Event{type: :compaction_started}
    send(worker, :go)
    assert_receive %Yach.Event{type: :turn_finished}, 1_000
  end

  defp start_session do
    {:ok, id} = Sessions.start(model: "openai:gpt-4o-mini")
    on_exit(fn -> Sessions.stop(id) end)
    :ok = Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)
    id
  end

  defp response(messages) do
    assistant = %Sycophant.Message{role: :assistant, content: "SUMMARY"}

    {:ok,
     %Sycophant.Response{
       model: "openai:gpt-4o-mini",
       text: "SUMMARY",
       tool_calls: [],
       finish_reason: :stop,
       usage: %Sycophant.Usage{input_tokens: 1, output_tokens: 1},
       context: %Sycophant.Context{messages: messages ++ [assistant]}
     }}
  end
end
