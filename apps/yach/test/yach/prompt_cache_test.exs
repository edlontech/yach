defmodule Yach.PromptCacheTest do
  use ExUnit.Case, async: false

  alias Yach.PromptCache

  defp prompt_cache(opts) do
    previous = Application.get_env(:yach, :prompt_cache)
    Application.put_env(:yach, :prompt_cache, opts)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:yach, :prompt_cache, previous),
        else: Application.delete_env(:yach, :prompt_cache)
    end)
  end

  test "defaults keep root sessions warm for 15 minutes with a 5 minute ttl" do
    prompt_cache([])

    assert PromptCache.retention("anthropic:claude") == nil
    assert PromptCache.ttl("anthropic:claude") == 300_000
    assert PromptCache.keepalive("anthropic:claude") == {270_000, 900_000}
  end

  test "retention is keyed by the model spec prefix and turns pings off" do
    prompt_cache(retention: [anthropic: "1h", openai: "24h"])

    assert PromptCache.retention("anthropic:claude") == "1h"
    assert PromptCache.ttl("anthropic:claude") == 3_600_000
    assert PromptCache.keepalive("anthropic:claude") == :off

    assert PromptCache.retention("openai:gpt-5") == "24h"
    assert PromptCache.ttl("openai:gpt-5") == 86_400_000
    assert PromptCache.retention("google:gemini") == nil
    assert PromptCache.keepalive("google:gemini") == {270_000, 900_000}
  end

  test "the ChatGPT plan route ignores retention and keeps pinging" do
    prompt_cache(retention: [chatgpt: "24h", openai: "24h"])

    assert PromptCache.retention("chatgpt:gpt-5") == nil
    assert PromptCache.ttl("chatgpt:gpt-5") == 300_000
    assert PromptCache.keepalive("chatgpt:gpt-5") == {270_000, 900_000}
  end

  test "retention none disables keepalive and indicator ttl" do
    prompt_cache(retention: [anthropic: "none"])

    assert PromptCache.keepalive("anthropic:claude") == :off
    assert PromptCache.ttl("anthropic:claude") == nil
  end

  test "a zero window disables keepalive" do
    prompt_cache(keepalive_window: 0, keepalive_interval: 50)

    assert PromptCache.keepalive("anthropic:claude") == :off
  end
end
