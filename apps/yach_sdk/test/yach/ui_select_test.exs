defmodule Yach.UISelectTest do
  use ExUnit.Case, async: true

  @options [%{label: "A", description: "first"}, %{label: "B", description: nil}]

  test "select without a session server is :no_session" do
    assert Yach.UI.select(%{}, "Pick?", @options, []) == {:error, :no_session}
  end

  test "bad options, multi and timeout are refused before any call" do
    ctx = %{server: self()}

    # An empty list is outside what select/4 accepts, so ask at runtime only.
    # credo:disable-for-next-line Credo.Check.Refactor.Apply
    assert_raise ArgumentError, fn -> apply(Yach.UI, :select, [ctx, "Pick?", [], []]) end
    assert_raise ArgumentError, fn -> Yach.UI.select(ctx, "Pick?", [%{description: "x"}], []) end
    assert_raise ArgumentError, fn -> Yach.UI.select(ctx, "Pick?", @options, multi: "yes") end
    assert_raise ArgumentError, fn -> Yach.UI.select(ctx, "Pick?", @options, timeout: -1) end
  end
end
