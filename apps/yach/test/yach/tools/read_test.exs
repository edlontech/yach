defmodule Yach.Tools.ReadTest do
  use ExUnit.Case, async: true

  alias Yach.Tools.Read

  @tag :tmp_dir
  test "reads relative paths and selects one-based line ranges", %{tmp_dir: cwd} do
    File.write!(Path.join(cwd, "a.txt"), "first\nsecond\nthird\n")
    ctx = %{session_id: "s", tool_call_id: "c", cwd: cwd}
    assert {:ok, "first\nsecond\nthird\n"} = Read.call(%{"path" => "a.txt"}, ctx)
    assert {:ok, "second\n"} = Read.call(%{"path" => "a.txt", "offset" => 2, "limit" => 1}, ctx)
    assert {:error, "no such file: " <> _} = Read.call(%{"path" => "missing.txt"}, ctx)
    assert {:error, _} = Read.call(%{"path" => "a.txt", "offset" => "2"}, ctx)
    assert {:error, _} = Read.call(%{"path" => "a.txt", "limit" => -1}, ctx)
  end

  test "exposes a manual tool with string-keyed schema" do
    spec = Read.spec()
    assert spec.function == nil
    assert spec.parameters["required"] == ["path"]
    assert Map.has_key?(spec.parameters["properties"], "offset")
  end
end
