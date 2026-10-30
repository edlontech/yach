defmodule Yach.ProviderTest do
  use ExUnit.Case, async: false
  alias Yach.Tools.Read

  setup do
    Mimic.set_mimic_global()
    :ok
  end

  test "to_sycophant/1 builds a provider tool without a callable" do
    spec = Read.spec() |> Yach.Tool.normalize_spec!()

    assert %Sycophant.Tool{name: "read", function: nil, parameters: parameters} =
             Yach.Provider.to_sycophant(spec)

    assert parameters == spec.parameters
  end

  test "passes the given tools and system prompt, forwards chunks, and stamps metadata" do
    caller = self()
    specs = Enum.map([Yach.Tools.Read, Yach.Tools.Bash], &Yach.Tool.normalize_spec!(&1.spec()))

    Mimic.expect(Sycophant, :generate_text, fn model, messages, opts ->
      assert model == "fake:model"

      assert [
               %Sycophant.Message{role: :system, content: "be brief"},
               %Sycophant.Message{role: :user, content: "hi"}
             ] = messages

      assert opts[:tools] == Enum.map(specs, &Yach.Provider.to_sycophant/1)
      assert Enum.map(opts[:tools], & &1.name) == ["read", "bash"]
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
               &send(self(), {:chunk, &1}),
               tools: specs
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
             Yach.Provider.request("fake:m", nil, [], &send(self(), {:chunk, &1}), tools: [])

    assert_receive {:chunk, %Sycophant.StreamChunk{type: :failed}}
  end

  describe "tool_choice" do
    setup do
      caller = self()

      Mimic.stub(Sycophant, :generate_text, fn model, messages, opts ->
        send(caller, {:request, model, opts})

        {:ok,
         %Sycophant.Response{
           model: model,
           context: %Sycophant.Context{messages: messages ++ [Sycophant.Message.assistant("ok")]}
         }}
      end)

      :ok
    end

    test "disables tool use without changing the advertised tools" do
      specs = [Yach.Tool.normalize_spec!(Read.spec())]
      stream = fn _ -> :ok end

      assert {:ok, _} = Yach.Provider.request("fake:model", nil, [], stream, tools: specs)
      assert_receive {:request, "fake:model", default_opts}
      refute Keyword.has_key?(default_opts, :tool_choice)

      assert {:ok, _} =
               Yach.Provider.request("fake:model", nil, [], stream,
                 tools: specs,
                 tool_choice: :none
               )

      assert_receive {:request, "fake:model", opts}
      assert opts[:tool_choice] == :none
      assert opts[:tools] == default_opts[:tools]
      assert [%Sycophant.Tool{name: "read"}] = opts[:tools]
    end

    test "omits an explicitly nil choice" do
      assert {:ok, _} =
               Yach.Provider.request("fake:model", nil, [], fn _ -> :ok end,
                 tools: [],
                 tool_choice: nil
               )

      assert_receive {:request, "fake:model", opts}
      refute Keyword.has_key?(opts, :tool_choice)
    end

    test "forwards the choice through the ChatGPT dispatch path" do
      Mimic.expect(Yach.Auth.ChatGPT, :access_token, fn -> {:ok, "test-token"} end)

      assert {:ok, _} =
               Yach.Provider.request("chatgpt:gpt-5", nil, [], fn _ -> :ok end,
                 tools: [],
                 tool_choice: :none
               )

      assert_receive {:request, "openai:gpt-5", opts}
      assert opts[:tool_choice] == :none
      assert opts[:credentials] == %{access_token: "test-token"}
    end
  end

  describe "cache_retention" do
    setup do
      caller = self()
      previous = Application.get_env(:yach, :prompt_cache)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:yach, :prompt_cache, previous),
          else: Application.delete_env(:yach, :prompt_cache)
      end)

      Mimic.stub(Sycophant, :generate_text, fn model, messages, opts ->
        send(caller, {:request, model, opts})

        {:ok,
         %Sycophant.Response{
           model: model,
           context: %Sycophant.Context{messages: messages ++ [Sycophant.Message.assistant("ok")]}
         }}
      end)

      :ok
    end

    test "is sent only for providers with configured retention, keyed by the original spec" do
      Application.put_env(:yach, :prompt_cache, retention: [anthropic: "1h", openai: "24h"])
      Mimic.stub(Yach.Auth.ChatGPT, :access_token, fn -> {:ok, "test-token"} end)

      {:ok, _} = Yach.Provider.request("anthropic:claude", nil, [], fn _ -> :ok end, tools: [])
      assert_receive {:request, "anthropic:claude", opts}
      assert opts[:cache_retention] == "1h"

      {:ok, _} = Yach.Provider.request("openai:gpt-5", nil, [], fn _ -> :ok end, tools: [])
      assert_receive {:request, "openai:gpt-5", opts}
      assert opts[:cache_retention] == "24h"

      {:ok, _} = Yach.Provider.request("chatgpt:gpt-5", nil, [], fn _ -> :ok end, tools: [])
      assert_receive {:request, "openai:gpt-5", opts}
      refute Keyword.has_key?(opts, :cache_retention)
    end
  end

  describe "reasoning_effort" do
    setup do
      caller = self()

      Mimic.stub(Sycophant, :generate_text, fn model, messages, opts ->
        send(caller, {:opts, opts})

        {:ok,
         %Sycophant.Response{
           model: model,
           context: %Sycophant.Context{messages: messages ++ [Sycophant.Message.assistant("ok")]}
         }}
      end)

      :ok
    end

    defp request(model, effort),
      do:
        Yach.Provider.request(model, nil, [], fn _ -> :ok end,
          tools: [],
          reasoning_effort: effort
        )

    test "is sent to reasoning models, with Anthropic max_tokens raised to the output limit" do
      {:ok, _} = request("openai:gpt-5", :high)
      assert_receive {:opts, opts}
      assert opts[:reasoning_effort] == :high
      refute Keyword.has_key?(opts, :max_tokens)

      {:ok, _} = request("anthropic:claude-haiku-4-5-20251001", :high)
      assert_receive {:opts, opts}
      assert opts[:reasoning_effort] == :high
      assert opts[:max_tokens] == 64_000
    end

    test "is dropped for non-reasoning models and when unset" do
      {:ok, _} = request("openai:gpt-4o-mini", :high)
      assert_receive {:opts, opts}
      refute Keyword.has_key?(opts, :reasoning_effort)

      {:ok, _} = request("anthropic:claude-haiku-4-5-20251001", nil)
      assert_receive {:opts, opts}
      refute Keyword.has_key?(opts, :reasoning_effort)
      refute Keyword.has_key?(opts, :max_tokens)
    end
  end
end
