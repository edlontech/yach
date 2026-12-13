defmodule Yach.ModelsChatGPTTest do
  use ExUnit.Case, async: false

  alias Yach.Models

  for status <- [:signed_out, {:signed_in, %{plan_usage?: false}}] do
    test "does not fetch account models when status is #{inspect(status)}" do
      Mimic.expect(Yach.Auth.ChatGPT, :status, fn -> unquote(Macro.escape(status)) end)
      Mimic.reject(Yach.Auth.ChatGPT, :models, 0)

      refute Enum.any?(Models.available(), &String.starts_with?(&1.spec, "chatgpt:"))
    end
  end

  test "any_configured? counts a plan-usage ChatGPT sign-in without listing models" do
    Mimic.expect(Yach.Auth.ChatGPT, :status, fn -> {:signed_in, %{plan_usage?: true}} end)
    Mimic.reject(Yach.Auth.ChatGPT, :models, 0)

    assert Models.any_configured?()
  end

  test "an eligible account with no models adds no entries" do
    Mimic.expect(Yach.Auth.ChatGPT, :status, fn -> {:signed_in, %{plan_usage?: true}} end)
    Mimic.expect(Yach.Auth.ChatGPT, :models, fn -> [] end)

    refute Enum.any?(Models.available(), &String.starts_with?(&1.spec, "chatgpt:"))
  end

  test "refresh: true lists account models again instead of reading the cache" do
    Mimic.expect(Yach.Auth.ChatGPT, :status, fn -> {:signed_in, %{plan_usage?: true}} end)
    Mimic.reject(Yach.Auth.ChatGPT, :models, 0)

    Mimic.expect(Yach.Auth.ChatGPT, :refresh_models, fn ->
      [%{slug: "gpt-4o", display_name: "GPT-4o"}]
    end)

    assert %{spec: "chatgpt:gpt-4o", name: "GPT-4o (ChatGPT plan)"} in Models.available(
             refresh: true
           )
  end

  test "maps only ChatGPT specs to the OpenAI catalog" do
    assert Models.catalog_spec("chatgpt:x") == "openai:x"
    assert Models.catalog_spec("openai:x") == "openai:x"
    assert Models.catalog_spec("anthropic:x") == "anthropic:x"
  end

  test "appends only tool-capable account models in account order after API-key models" do
    Mimic.expect(Yach.Auth.ChatGPT, :status, fn -> :signed_out end)
    api_models = Models.available()

    Mimic.expect(Yach.Auth.ChatGPT, :status, fn -> {:signed_in, %{plan_usage?: true}} end)

    Mimic.expect(Yach.Auth.ChatGPT, :models, fn ->
      [
        %{slug: "gpt-4o", display_name: "GPT-4o"},
        %{slug: "unknown-model", display_name: "Unknown"},
        %{slug: "gpt-4o-mini", display_name: "GPT-4o mini"}
      ]
    end)

    assert Models.available() ==
             api_models ++
               [
                 %{spec: "chatgpt:gpt-4o", name: "GPT-4o (ChatGPT plan)"},
                 %{spec: "chatgpt:gpt-4o-mini", name: "GPT-4o mini (ChatGPT plan)"}
               ]
  end
end
