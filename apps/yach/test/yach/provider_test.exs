defmodule Yach.ProviderTest do
  use ExUnit.Case, async: false

  setup do
    Mimic.set_mimic_global()
    :ok
  end

  test "passes registry tools and system prompt, forwards chunks, and stamps metadata" do
    caller = self()

    Mimic.expect(Sycophant, :generate_text, fn model, messages, opts ->
      assert model == "fake:model"

      assert [
               %Sycophant.Message{role: :system, content: "be brief"},
               %Sycophant.Message{role: :user, content: "hi"}
             ] = messages

      assert opts[:tools] == Yach.Provider.tool_specs()
      assert Enum.sort(Enum.map(opts[:tools], & &1.name)) == ["bash", "edit", "read", "write"]
      assert Enum.all?(opts[:tools], &is_nil(&1.function))

      for fragment <- ["hello", " world"] do
        opts[:stream].(%Sycophant.StreamChunk{type: :text_delta, data: fragment})
      end

      opts[:stream].(%Sycophant.StreamChunk{type: :done})
      send(caller, {:received_messages, messages})

      {:ok,
       %Sycophant.Response{
         model: model,
         text: "hello world",
         finish_reason: :stop,
         usage: %Sycophant.Usage{input_tokens: 1, output_tokens: 1},
         context: %Sycophant.Context{
           messages: messages ++ [Sycophant.Message.assistant("hello world")]
         }
       }}
    end)

    assert {:ok, assistant} =
             Yach.Provider.request(
               "fake:model",
               "be brief",
               [Sycophant.Message.user("hi")],
               &send(self(), {:chunk, &1})
             )

    assert assistant.content == "hello world"
    assert assistant.metadata["model"] == "fake:model"
    assert assistant.metadata["finish_reason"] == "stop"
    assert assistant.metadata["usage"]["input_tokens"] == 1
    assert_receive {:chunk, %Sycophant.StreamChunk{type: :text_delta, data: "hello"}}
    assert_receive {:chunk, %Sycophant.StreamChunk{type: :text_delta, data: " world"}}
    assert_receive {:chunk, %Sycophant.StreamChunk{type: :done}}
    assert_receive {:received_messages, _}
  end

  test "wraps a provider failure without losing its cause" do
    cause = %Sycophant.Error.Provider.RateLimited{}

    Mimic.expect(Sycophant, :generate_text, fn _model, _messages, opts ->
      opts[:stream].(%Sycophant.StreamChunk{type: :failed, data: cause})
      {:error, cause}
    end)

    assert {:error, %Yach.Error.Provider.RequestFailed{cause: ^cause}} =
             Yach.Provider.request("fake:m", nil, [], &send(self(), {:chunk, &1}))

    assert_receive {:chunk, %Sycophant.StreamChunk{type: :failed}}
  end
end
