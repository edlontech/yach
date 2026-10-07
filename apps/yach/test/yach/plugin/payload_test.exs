defmodule Yach.Plugin.PayloadTest do
  use ExUnit.Case, async: true

  alias Yach.Plugin.Payload

  test "messages become string-keyed plain data" do
    call = %Sycophant.ToolCall{id: "c1", name: "read", arguments: %{"path" => "x"}}
    assistant = %{Sycophant.Message.assistant("look") | tool_calls: [call]}
    result = Sycophant.Message.tool_result(call, "contents")

    assert Payload.message(assistant) == %{
             "role" => "assistant",
             "content" => "look",
             "tool_calls" => [%{"id" => "c1", "name" => "read", "arguments" => %{"path" => "x"}}],
             "tool_call_id" => nil
           }

    assert %{
             "role" => "tool_result",
             "tool_call_id" => "c1",
             "content" => "contents",
             "tool_calls" => nil
           } =
             Payload.message(result)
  end

  test "model_payload carries read-only history, model and tools with an empty context" do
    rows = [%Yach.Store.Message{message: Sycophant.Message.user("hi")}]
    spec = %{name: "echo", description: "d", parameters: %{"type" => "object"}}

    assert Payload.model_payload("base", rows, "fake:m", [spec]) == %{
             "system_prompt" => "base",
             "context" => [],
             "history" => [
               %{"role" => "user", "content" => "hi", "tool_calls" => nil, "tool_call_id" => nil}
             ],
             "model" => "fake:m",
             "tools" => [
               %{
                 "name" => "echo",
                 "description" => "d",
                 "parameters" => %{"type" => "object"},
                 "strict" => false
               }
             ]
           }
  end
end
