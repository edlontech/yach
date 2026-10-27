defmodule Yach.ProviderUsageTest do
  use Yach.DataCase

  alias Yach.Repo
  alias Yach.Store.UsageRecord

  @attribution %{kind: :turn, session_id: "s1", cwd: "/tmp/project"}

  setup do
    Mimic.set_mimic_global()
    :ok
  end

  defp respond(usage) do
    Mimic.expect(Sycophant, :generate_text, fn model, _messages, _opts ->
      {:ok,
       %Sycophant.Response{
         model: model,
         finish_reason: :stop,
         usage: usage,
         context: %Sycophant.Context{messages: [Sycophant.Message.assistant("ok")]}
       }}
    end)
  end

  defp request(model, opts),
    do: Yach.Provider.request(model, nil, [], fn _ -> :ok end, [tools: []] ++ opts)

  test "records one row per successful request with usage" do
    respond(%Sycophant.Usage{input_tokens: 10, output_tokens: 2, total_cost: 0.5})

    assert {:ok, _message} = request("openai:m", usage: @attribution)

    assert [record] = Repo.all(UsageRecord)

    assert %{model: "openai:m", kind: "turn", session_id: "s1", cwd: "/tmp/project"} = record
    assert %{input_tokens: 10, output_tokens: 2, cost: 0.5, plan: false} = record
  end

  test "chatgpt route records the chatgpt spec as plan" do
    Mimic.expect(Yach.Auth.ChatGPT, :access_token, fn -> {:ok, "token"} end)
    respond(%Sycophant.Usage{input_tokens: 3, output_tokens: 1})

    assert {:ok, _message} = request("chatgpt:test-slug", usage: @attribution)
    assert [%{model: "chatgpt:test-slug", plan: true}] = Repo.all(UsageRecord)
  end

  test "no usage option, no row" do
    respond(%Sycophant.Usage{input_tokens: 10, output_tokens: 2})

    assert {:ok, _message} = request("openai:m", [])
    assert Repo.all(UsageRecord) == []
  end

  test "provider error, no row" do
    Mimic.expect(Sycophant, :generate_text, fn _model, _messages, _opts ->
      {:error, %RuntimeError{message: "boom"}}
    end)

    assert {:error, %Yach.Error.Provider.RequestFailed{}} =
             request("openai:m", usage: @attribution)

    assert Repo.all(UsageRecord) == []
  end
end
