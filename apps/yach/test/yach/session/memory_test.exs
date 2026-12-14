defmodule Yach.Session.MemoryTest do
  use Yach.DataCase

  alias Yach.Memory
  alias Yach.Session
  alias Yach.Sessions

  @moduletag :tmp_dir

  setup %{tmp_dir: cwd} do
    Mimic.set_mimic_global()
    on_exit(fn -> File.rm_rf!(Memory.dir(cwd)) end)
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, opts ->
      send(owner, {:request, messages, opts[:tools]})

      {:ok,
       %Sycophant.Response{
         model: model,
         text: "ok",
         finish_reason: :stop,
         context: %Sycophant.Context{messages: messages ++ [Sycophant.Message.assistant("ok")]}
       }}
    end)

    {:ok, id} = Sessions.start(model: "fake:m", cwd: cwd)
    on_exit(fn -> Sessions.stop(id) end)
    %{id: id, cwd: cwd}
  end

  test "saving the first memory keeps the provider prefix across turns and resume", %{
    id: id,
    cwd: cwd
  } do
    request(id)
    {messages, tools} = request(id)
    prefix = :erlang.term_to_binary({messages, tools})

    {:ok, _} = Memory.save(cwd, "style", "Short commits", "preference", "One line.")
    assert {:ok, text} = Memory.read(cwd, "style")
    assert text =~ "One line."
    {next, next_tools} = request(id)
    assert :erlang.term_to_binary({Enum.take(next, length(messages)), next_tools}) == prefix

    :ok = Sessions.stop(id)
    {:ok, ^id} = Sessions.resume(id)
    {resumed, resumed_tools} = request(id)
    assert :erlang.term_to_binary({Enum.take(resumed, length(messages)), resumed_tools}) == prefix
  end

  defp request(id) do
    :ok = Session.subscribe(id)
    :ok = Session.prompt(id, "hi")
    assert_receive {:request, messages, tools}, 2_000

    assert_receive %Yach.Event{
                     session_id: ^id,
                     type: :turn_finished,
                     data: %{outcome: :completed}
                   },
                   2_000

    :ok = Session.unsubscribe(id)
    {messages, tools}
  end
end
