defmodule Yach.PromptCacheTest do
  use ExUnit.Case, async: false

  alias Yach.PromptCache

  import Yach.SettingsHelper, only: [put_settings: 1]

  defp prompt_cache(pairs), do: put_settings(for {k, v} <- pairs, do: {"prompt_cache." <> k, v})

  test "defaults keep root sessions warm for 15 minutes with a 5 minute ttl" do
    prompt_cache([])

    assert PromptCache.retention("anthropic:claude") == nil
    assert PromptCache.ttl("anthropic:claude") == 300_000
    assert PromptCache.keepalive("anthropic:claude") == {270_000, 900_000}
  end

  test "retention is keyed by the model spec prefix and turns pings off" do
    prompt_cache([{"retention.anthropic", "1h"}, {"retention.openai", "24h"}])

    assert PromptCache.retention("anthropic:claude") == "1h"
    assert PromptCache.ttl("anthropic:claude") == 3_600_000
    assert PromptCache.keepalive("anthropic:claude") == :off

    assert PromptCache.retention("openai:gpt-5") == "24h"
    assert PromptCache.ttl("openai:gpt-5") == 86_400_000
    assert PromptCache.retention("google:gemini") == nil
    assert PromptCache.keepalive("google:gemini") == {270_000, 900_000}
  end

  test "the ChatGPT plan route ignores retention and keeps pinging" do
    prompt_cache([{"retention.openai", "24h"}])

    assert PromptCache.retention("chatgpt:gpt-5") == nil
    assert PromptCache.ttl("chatgpt:gpt-5") == 300_000
    assert PromptCache.keepalive("chatgpt:gpt-5") == {270_000, 900_000}
  end

  test "retention none disables keepalive and indicator ttl" do
    prompt_cache([{"retention.anthropic", "none"}])

    assert PromptCache.keepalive("anthropic:claude") == :off
    assert PromptCache.ttl("anthropic:claude") == nil
  end

  test "a zero window disables keepalive" do
    prompt_cache([{"keepalive_window", "0s"}, {"keepalive_interval", "50ms"}])

    assert PromptCache.keepalive("anthropic:claude") == :off
  end
end
