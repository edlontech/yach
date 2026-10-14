defmodule YachTui.BrowserTest do
  use ExUnit.Case, async: true

  test "returns :ok without waiting for the opener" do
    {micros, result} = :timer.tc(fn -> YachTui.Browser.open("/nonexistent/yach-browser-test") end)
    assert result == :ok
    assert micros < 50_000
  end
end
