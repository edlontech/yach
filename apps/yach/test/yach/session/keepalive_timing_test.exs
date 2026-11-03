defmodule Yach.Session.KeepaliveTimingTest do
  use ExUnit.Case, async: false

  alias Yach.PromptCache
  alias Yach.Session.Keepalive

  setup do
    Mimic.set_mimic_global()
    :ok
  end

  test "a window opens only when pings are on" do
    Mimic.stub(PromptCache, :keepalive, fn "m" -> {100, 1_000} end)
    assert Keepalive.window_end("m", 5_000) == 6_000

    Mimic.stub(PromptCache, :keepalive, fn "m" -> :off end)
    assert Keepalive.window_end("m", 5_000) == nil
  end

  test "the next ping is scheduled only while it lands inside the window" do
    Mimic.stub(PromptCache, :keepalive, fn "m" -> {100, 1_000} end)

    assert Keepalive.next_ping("m", 1_000, 900) == [{{:timeout, :keepalive}, 100, :ping}]
    assert Keepalive.next_ping("m", 1_000, 901) == []
    assert Keepalive.next_ping("m", nil, 0) == []

    Mimic.stub(PromptCache, :keepalive, fn "m" -> :off end)
    assert Keepalive.next_ping("m", 1_000, 0) == []
  end

  test "the cache expiry follows the model's TTL" do
    Mimic.stub(PromptCache, :ttl, fn "m" -> 300_000 end)
    assert Keepalive.cache_expiry("m") == {{:timeout, :cache_cold}, 300_000, :cold}

    Mimic.stub(PromptCache, :ttl, fn "m" -> nil end)
    assert Keepalive.cache_expiry("m") == nil
  end
end
