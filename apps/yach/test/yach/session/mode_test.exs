defmodule Yach.Session.ModeTest do
  use Yach.DataCase
  alias Yach.Session
  alias Yach.Sessions

  setup do
    Mimic.set_mimic_global()
    :ok
  end

  test "null modes read as ask and forks inherit the mode" do
    {:ok, id} = Sessions.start(model: "fake:m")
    on_exit(fn -> Sessions.stop(id) end)
    assert Session.info(id).permission_mode == :ask
    {:ok, session} = Yach.Store.fetch_session(id)
    {:ok, _} = Yach.Store.update_session(session, %{permission_mode: nil})
    :ok = Sessions.stop(id)
    {:ok, ^id} = Sessions.resume(id)
    assert Session.info(id).permission_mode == :ask

    {:ok, row} =
      Yach.Store.insert_message(%{
        id: Ecto.UUID.generate(),
        session_id: id,
        message: Sycophant.Message.user("fork here")
      })

    :ok = Session.set_mode(id, :yolo)
    {:ok, fork} = Sessions.fork(id, row.id)
    on_exit(fn -> Sessions.stop(fork) end)
    assert Session.info(fork).permission_mode == :yolo
  end

  test "tools receive the batch mode, model and turn id" do
    owner = self()

    Mimic.stub(Yach.Tools.Read, :call, fn _args, context ->
      send(owner, {:tool_context, context})
      {:ok, "contents"}
    end)

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      calls =
        if List.last(messages).role == :user,
          do: [%Sycophant.ToolCall{id: "c", name: "read", arguments: %{"path" => "x"}}],
          else: []

      assistant = %Sycophant.Message{role: :assistant, content: "done", tool_calls: calls}

      {:ok,
       %Sycophant.Response{
         model: model,
         tool_calls: calls,
         text: "done",
         context: %Sycophant.Context{messages: messages ++ [assistant]}
       }}
    end)

    {:ok, id} = Sessions.start(model: "fake:m", mode: :auto)
    on_exit(fn -> Sessions.stop(id) end)
    :ok = Session.subscribe(id)
    :ok = Session.prompt(id, "read x")
    assert_receive {:tool_context, %{mode: :auto, model: "fake:m", turn_id: turn_id}}, 1_000
    assert is_binary(turn_id)
    assert_receive %Yach.Event{type: :turn_finished}, 1_000
  end

  test "mode persists, broadcasts, cycles by command and rejects invalid updates" do
    {:ok, id} = Sessions.start(model: "fake:m", mode: :yolo)
    on_exit(fn -> Sessions.stop(id) end)
    :ok = Session.subscribe(id)
    assert Session.info(id).permission_mode == :yolo
    assert :ok = Session.set_mode(id, :auto)
    assert_receive %Yach.Event{type: :mode_changed, data: %{mode: :auto}}
    assert {:error, _} = Session.set_mode(id, :bogus)
    assert Session.info(id).permission_mode == :auto
    :ok = Sessions.stop(id)
    {:ok, ^id} = Sessions.resume(id)
    assert Session.info(id).permission_mode == :auto
    :ok = Session.command(id, "permissions-mode", "")
    assert_receive %Yach.Event{type: :mode_changed, data: %{mode: :yolo}}, 1_000
    :ok = Session.command(id, "permissions-mode", "ask")
    assert_receive %Yach.Event{type: :mode_changed, data: %{mode: :ask}}, 1_000
    :ok = Session.command(id, "permissions-mode", "nope")
    assert_receive %Yach.Event{type: :command_finished, data: %{result: {:error, _}}}, 1_000
  end
end
