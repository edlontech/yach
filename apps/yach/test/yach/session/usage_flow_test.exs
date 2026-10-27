defmodule Yach.Session.UsageFlowTest do
  use Yach.DataCase

  import Ecto.Query

  alias Yach.Repo
  alias Yach.Session
  alias Yach.Sessions
  alias Yach.Store.UsageRecord

  setup do
    Mimic.set_mimic_global()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      assistant = Sycophant.Message.assistant("reply")

      {:ok,
       %Sycophant.Response{
         model: model,
         text: "reply",
         finish_reason: :stop,
         usage: %Sycophant.Usage{input_tokens: 7, output_tokens: 3},
         context: %Sycophant.Context{messages: messages ++ [assistant]}
       }}
    end)

    {:ok, id} = Sessions.start(model: "fake:m")
    on_exit(fn -> Sessions.stop(id) end)
    Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)
    %{id: id}
  end

  test "a turn records a turn row", %{id: id} do
    assert :ok = Session.prompt(id, "hi")
    assert_receive %Yach.Event{type: :turn_finished}, 1_000

    cwd = Session.info(id).cwd
    assert [%{session_id: ^id, cwd: ^cwd, model: "fake:m"}] = rows("turn")
  end

  test "a compaction records a compaction row", %{id: id} do
    assert :ok = Session.prompt(id, "hi")
    assert_receive %Yach.Event{type: :turn_finished}, 1_000
    assert :ok = Session.compact(id, nil)
    assert_receive %Yach.Event{type: :compaction_finished, data: %{outcome: :ok}}, 1_000

    assert [%{session_id: ^id, input_tokens: 7}] = rows("compaction")
  end

  defp rows(kind), do: Repo.all(from u in UsageRecord, where: u.kind == ^kind)
end
