defmodule YachTui.TeamCommandTest do
  use ExUnit.Case, async: true

  test "forwards team posts to the runtime" do
    assert YachTui.Commands.parse("/team  heads up, rebasing main ") ==
             {:runtime, "team", "heads up, rebasing main"}
  end
end
