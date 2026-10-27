defmodule Yach.Session.EffortTest do
  use Yach.DataCase
  alias Yach.Session
  alias Yach.Sessions

  setup do
    Mimic.set_mimic_global()
    :ok
  end

  test "effort persists, broadcasts, is set by command and inherited by forks" do
    {:ok, id} = Sessions.start(model: "fake:m")
    on_exit(fn -> Sessions.stop(id) end)
    :ok = Session.subscribe(id)
    assert Session.info(id).reasoning_effort == nil

    :ok = Session.command(id, "effort", "high")
    assert_receive %Yach.Event{type: :effort_changed, data: %{effort: :high}}, 1_000
    :ok = Session.command(id, "effort", "")
    assert_receive %Yach.Event{type: :effort_changed, data: %{effort: :xhigh}}, 1_000
    :ok = Session.command(id, "effort", "nope")
    assert_receive %Yach.Event{type: :command_finished, data: %{result: {:error, _}}}, 1_000
    assert {:error, _} = Session.set_effort(id, :bogus)

    :ok = Sessions.stop(id)
    {:ok, ^id} = Sessions.resume(id)
    assert Session.info(id).reasoning_effort == :xhigh

    {:ok, row} =
      Yach.Store.insert_message(%{
        id: Ecto.UUID.generate(),
        session_id: id,
        message: Sycophant.Message.user("fork here")
      })

    {:ok, fork} = Sessions.fork(id, row.id)
    on_exit(fn -> Sessions.stop(fork) end)
    assert Session.info(fork).reasoning_effort == :xhigh

    :ok = Session.subscribe(fork)
    :ok = Session.command(fork, "effort", "default")

    assert_receive %Yach.Event{session_id: ^fork, type: :effort_changed, data: %{effort: nil}},
                   1_000

    assert Session.info(fork).reasoning_effort == nil
  end

  test "turn requests carry the session effort" do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, opts ->
      send(owner, {:effort, opts[:reasoning_effort]})

      {:ok,
       %Sycophant.Response{
         model: model,
         text: "done",
         context: %Sycophant.Context{messages: messages ++ [Sycophant.Message.assistant("done")]}
       }}
    end)

    {:ok, id} = Sessions.start(model: "fake:m")
    on_exit(fn -> Sessions.stop(id) end)
    :ok = Session.set_effort(id, :low)
    :ok = Session.prompt(id, "hi")
    assert_receive {:effort, :low}, 1_000
  end
end
