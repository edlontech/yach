defmodule Yach.Store.Types.SycophantMessageTest do
  use ExUnit.Case, async: true

  alias Yach.Store.Types.SycophantMessage, as: MessageType

  test "round trips user, tool-calling assistant and tool result messages" do
    calls = [
      %Sycophant.ToolCall{id: "c1", name: "read", arguments: %{"path" => "a.txt"}},
      %Sycophant.ToolCall{id: "c2", name: "bash", arguments: %{"command" => "pwd"}}
    ]

    messages = [
      Sycophant.Message.user("hello"),
      %{
        Sycophant.Message.assistant("one moment")
        | tool_calls: calls,
          metadata: %{"usage" => %{"input_tokens" => 1}}
      },
      %{
        Sycophant.Message.tool_result(hd(calls), "contents")
        | metadata: %{"status" => "ok", tool_name: "read"}
      }
    ]

    for message <- messages do
      assert {:ok, dumped} = MessageType.dump(message)
      assert {:ok, loaded} = MessageType.load(Jason.decode!(Jason.encode!(dumped)))
      assert loaded.role == message.role
      assert loaded.content == message.content
      assert loaded.tool_calls == message.tool_calls
      assert loaded.metadata == message.metadata

      if message.role == :tool_result do
        assert loaded.metadata.tool_name == "read"
        assert loaded.metadata["status"] == "ok"
      end
    end

    assert MessageType.cast(:bad) == :error
  end
end
