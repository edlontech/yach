defmodule Yach.Session.HistoryTest do
  use Yach.DataCase

  alias Yach.Session.History
  alias Yach.Store

  defp row(session_id, message, parent_id \\ nil) do
    {:ok, row} =
      Store.insert_message(%{session_id: session_id, message: message, parent_id: parent_id})

    row
  end

  test "loads root-first ancestor chains for independent branches" do
    assert History.load(nil) == []
    id = Ecto.UUID.generate()

    {:ok, _} =
      Store.insert_session(%{id: id, root_session_id: id, model: "fake:m", cwd: File.cwd!()})

    u1 = row(id, Sycophant.Message.user("u1"))
    a1 = row(id, Sycophant.Message.assistant("a1"), u1.id)
    u2 = row(id, Sycophant.Message.user("u2"), a1.id)
    a2 = row(id, Sycophant.Message.assistant("a2"), u2.id)
    u3 = row(id, Sycophant.Message.user("u3"), a1.id)

    assert Enum.map(History.load(a2.id), & &1.id) == [u1.id, a1.id, u2.id, a2.id]
    assert Enum.map(History.load(u3.id), & &1.id) == [u1.id, a1.id, u3.id]
  end

  test "finds unanswered calls within each assistant window" do
    c1 = %Sycophant.ToolCall{id: "c1", name: "read", arguments: %{}}
    c2 = %Sycophant.ToolCall{id: "c2", name: "bash", arguments: %{}}
    user = %{message: Sycophant.Message.user("hi")}
    assistant = fn calls -> %{message: %{Sycophant.Message.assistant("") | tool_calls: calls}} end
    result = fn call -> %{message: Sycophant.Message.tool_result(call, "ok")} end

    assert History.orphaned_tool_calls([user, assistant.([c1, c2]), result.(c1)]) == [c2]
    assert History.orphaned_tool_calls([assistant.([c1, c2]), result.(c1), result.(c2)]) == []
    assert History.orphaned_tool_calls([assistant.([c1]), assistant.([c2])]) == [c1, c2]

    reused = %{c1 | name: "another tool"}

    assert History.orphaned_tool_calls([
             assistant.([c1]),
             result.(c1),
             user,
             assistant.([reused])
           ]) == [reused]
  end

  test "finds background jobs without a notice" do
    start = fn call_id, metadata ->
      call = %Sycophant.ToolCall{id: call_id, name: "bash", arguments: %{}}
      message = Sycophant.Message.tool_result(call, "started")
      %{message: %{message | metadata: Map.merge(message.metadata, metadata)}}
    end

    notice = fn id ->
      message = Sycophant.Message.user("[job #{id} finished: exit 0]")
      %{message: %{message | metadata: %{"job" => %{"id" => id, "status" => "exit 0"}}}}
    end

    rows = [
      start.("c1", %{"job" => "j1"}),
      start.("c2", %{"job" => "j2"}),
      start.("c3", %{"job" => "j3"}),
      %{message: Sycophant.Message.user("hi")},
      notice.("j1"),
      start.("c4", %{"job_closed" => "j3"})
    ]

    assert History.orphaned_jobs(rows) == ["j2"]
  end

  test "finds spawned agents without a result" do
    result = fn call_id, metadata ->
      call = %Sycophant.ToolCall{id: call_id, name: "agents", arguments: %{}}
      message = Sycophant.Message.tool_result(call, "ok")
      %{message: %{message | metadata: Map.merge(message.metadata, metadata)}}
    end

    notice = fn handle ->
      message = Sycophant.Message.user("[#{handle} finished: done]")
      meta = %{"agent_result" => %{"handle" => handle, "status" => "done"}}
      %{message: %{message | metadata: meta}}
    end

    rows = [
      result.("c1", %{"agent" => "engineer-1"}),
      result.("c2", %{"agent" => "engineer-2"}),
      result.("c3", %{"agent" => "engineer-3"}),
      result.("c4", %{"agent" => "engineer-4"}),
      %{message: Sycophant.Message.user("hi")},
      notice.("engineer-1"),
      result.("c5", %{"agent_closed" => ["engineer-3", "engineer-4"]})
    ]

    assert History.orphaned_agents(rows) == ["engineer-2"]
  end
end
