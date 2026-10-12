defmodule Yach.UIInputTest do
  use ExUnit.Case, async: true

  test "input without a session server is :no_session" do
    assert Yach.UI.input(%{}, "Name?", []) == {:error, :no_session}
  end

  test "a negative timeout is refused before any call" do
    assert_raise ArgumentError, fn -> Yach.UI.input(%{server: self()}, "Name?", timeout: -1) end
  end
end
