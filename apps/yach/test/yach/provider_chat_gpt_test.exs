defmodule Yach.ProviderChatGPTTest do
  use ExUnit.Case, async: false

  alias Yach.Error.Provider.ChatGPT
  alias Yach.Error.Provider.RequestFailed
  alias Yach.Tools.Read

  setup do
    Mimic.set_mimic_global()
    :ok
  end

  test "routes ChatGPT requests with only the access token, tools and stream" do
    previous = System.get_env("OPENAI_API_KEY")

    on_exit(fn ->
      if previous,
        do: System.put_env("OPENAI_API_KEY", previous),
        else: System.delete_env("OPENAI_API_KEY")
    end)

    System.put_env("OPENAI_API_KEY", "sk-test")
    stream = &send(self(), {:chunk, &1})
    spec = Yach.Tool.normalize_spec!(Read.spec())
    Mimic.expect(Yach.Auth.ChatGPT, :access_token, fn -> {:ok, "test-access-token"} end)

    Mimic.expect(Sycophant, :generate_text, fn model, messages, opts ->
      assert model == "openai:test-slug"

      assert [
               %Sycophant.Message{role: :system, content: "be brief"},
               %Sycophant.Message{role: :user, content: "hi"}
             ] = messages

      assert opts[:credentials] == %{access_token: "test-access-token"}
      assert opts[:tools] == [Yach.Provider.to_sycophant(spec)]
      assert opts[:stream] == stream
      opts[:stream].(%Sycophant.StreamChunk{type: :done})

      {:ok,
       %Sycophant.Response{
         model: model,
         finish_reason: :stop,
         context: %Sycophant.Context{messages: [Sycophant.Message.assistant("hello")]}
       }}
    end)

    assert {:ok, assistant} =
             Yach.Provider.request(
               "chatgpt:test-slug",
               "be brief",
               [Sycophant.Message.user("hi")],
               stream,
               tools: [spec]
             )

    assert assistant.content == "hello"
    assert assistant.metadata["model"] == "openai:test-slug"
    assert_receive {:chunk, %Sycophant.StreamChunk{type: :done}}
  end

  test "keys the prompt cache by session for ChatGPT and API requests" do
    Mimic.expect(Yach.Auth.ChatGPT, :access_token, fn -> {:ok, "test-access-token"} end)

    Mimic.expect(Sycophant, :generate_text, fn "openai:test-slug", _messages, opts ->
      assert opts[:credentials] == %{access_token: "test-access-token", session_id: "sess-1"}
      assert opts[:cache_key] == "sess-1"
      {:error, %Sycophant.Error.Provider.RateLimited{}}
    end)

    assert {:error, _} =
             Yach.Provider.request("chatgpt:test-slug", nil, [], fn _ -> :ok end,
               tools: [],
               session: "sess-1"
             )

    Mimic.expect(Sycophant, :generate_text, fn "openai:test-slug", _messages, opts ->
      refute Keyword.has_key?(opts, :credentials)
      assert opts[:cache_key] == "sess-1"
      {:error, %Sycophant.Error.Provider.RateLimited{}}
    end)

    assert {:error, _} =
             Yach.Provider.request("openai:test-slug", nil, [], fn _ -> :ok end,
               tools: [],
               session: "sess-1"
             )
  end

  for {code, reason} <- [
        {"subscription_sharing_usage_limit_exceeded", :usage_limit},
        {"subscription_sharing_user_not_eligible", :not_eligible},
        {"subscription_sharing_usage_unavailable", :unavailable},
        {"chatpass_v2_unknown", :subscription},
        {"subscription_sharing_invalid_user", :relogin}
      ] do
    test "maps subscription code #{code} only for ChatGPT requests" do
      code = unquote(code)
      reason = unquote(reason)
      cause = %Sycophant.Error.Provider.SubscriptionError{code: code, request_id: "req-test"}
      Mimic.expect(Yach.Auth.ChatGPT, :access_token, fn -> {:ok, "test-access-token"} end)

      Mimic.expect(Sycophant, :generate_text, 2, fn _model, _messages, _opts ->
        {:error, cause}
      end)

      assert {:error,
              %RequestFailed{
                cause: %ChatGPT{reason: ^reason, code: ^code, request_id: "req-test"}
              }} =
               Yach.Provider.request("chatgpt:test-slug", nil, [], fn _ -> :ok end, tools: [])

      assert {:error, %RequestFailed{cause: ^cause}} =
               Yach.Provider.request("openai:test-slug", nil, [], fn _ -> :ok end, tools: [])
    end
  end

  test "maps authentication failures only for ChatGPT requests" do
    cause = %Sycophant.Error.Provider.AuthenticationFailed{status: 401}
    Mimic.expect(Yach.Auth.ChatGPT, :access_token, fn -> {:ok, "test-access-token"} end)
    Mimic.expect(Sycophant, :generate_text, 2, fn _model, _messages, _opts -> {:error, cause} end)

    assert {:error, %RequestFailed{cause: %ChatGPT{reason: :relogin}}} =
             Yach.Provider.request("chatgpt:test-slug", nil, [], fn _ -> :ok end, tools: [])

    assert {:error, %RequestFailed{cause: ^cause}} =
             Yach.Provider.request("openai:test-slug", nil, [], fn _ -> :ok end, tools: [])
  end

  test "preserves other causes and leaves API credentials to Sycophant" do
    cause = %Sycophant.Error.Provider.RateLimited{}
    Mimic.expect(Yach.Auth.ChatGPT, :access_token, fn -> {:ok, "test-access-token"} end)

    Mimic.expect(Sycophant, :generate_text, fn "openai:test-slug", _messages, opts ->
      assert opts[:credentials] == %{access_token: "test-access-token"}
      {:error, cause}
    end)

    assert {:error, %RequestFailed{cause: ^cause}} =
             Yach.Provider.request("chatgpt:test-slug", nil, [], fn _ -> :ok end, tools: [])

    Mimic.reject(Yach.Auth.ChatGPT, :access_token, 0)

    Mimic.expect(Sycophant, :generate_text, fn "openai:test-slug", _messages, opts ->
      refute Keyword.has_key?(opts, :credentials)
      {:error, cause}
    end)

    assert {:error, %RequestFailed{cause: ^cause}} =
             Yach.Provider.request("openai:test-slug", nil, [], fn _ -> :ok end, tools: [])
  end

  test "wraps token failures without calling Sycophant" do
    cause = %ChatGPT{reason: :signed_out}
    Mimic.expect(Yach.Auth.ChatGPT, :access_token, fn -> {:error, cause} end)
    Mimic.reject(Sycophant, :generate_text, 3)

    assert {:error, %RequestFailed{cause: ^cause}} =
             Yach.Provider.request("chatgpt:test-slug", nil, [], fn _ -> :ok end, tools: [])
  end
end
