defmodule Yach.Tools.BashTest do
  use ExUnit.Case, async: true

  alias Yach.Tools.Bash

  @tag :tmp_dir
  test "returns output and exit status in the session directory", %{tmp_dir: cwd} do
    ctx = %{session_id: "s", tool_call_id: "c", cwd: cwd}
    assert {:ok, "hi\n"} = Bash.call(%{"command" => "echo hi"}, ctx)
    assert {:ok, "\n[exit 3]"} = Bash.call(%{"command" => "exit 3"}, ctx)
    assert {:ok, output} = Bash.call(%{"command" => "pwd"}, ctx)
    assert String.trim(output) == cwd
  end

  test "exposes a manual tool with string-keyed schema" do
    spec = Bash.spec()
    assert spec.function == nil
    assert spec.parameters["required"] == ["command"]
    assert Map.has_key?(spec.parameters["properties"], "command")
  end
end
