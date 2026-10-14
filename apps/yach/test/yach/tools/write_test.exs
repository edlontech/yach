defmodule Yach.Tools.WriteTest do
  use ExUnit.Case, async: true

  alias Yach.Tools.Write

  @tag :tmp_dir
  test "creates nested directories and overwrites existing files", %{tmp_dir: cwd} do
    ctx = %{session_id: "s", tool_call_id: "c", cwd: cwd}
    path = Path.join(cwd, "x/y/z.txt")

    assert {:ok, "created x/y/z.txt (1 lines, 5 bytes)"} =
             Write.call(%{"path" => "x/y/z.txt", "content" => "héll"}, ctx)

    assert File.read!(path) == "héll"

    assert {:ok, "overwrote " <> _} =
             Write.call(%{"path" => path, "content" => "a\nb\n"}, ctx)

    assert File.read!(path) == "a\nb\n"
    assert {:ok, "unchanged " <> _} = Write.call(%{"path" => path, "content" => "a\nb\n"}, ctx)
  end

  @tag :tmp_dir
  test "reports filesystem and argument errors", %{tmp_dir: cwd} do
    ctx = %{session_id: "s", tool_call_id: "c", cwd: cwd}
    File.write!(Path.join(cwd, "file"), "")

    assert {:error, "enotdir: " <> _} =
             Write.call(%{"path" => "file/inner.txt", "content" => "x"}, ctx)

    assert {:error, "missing path or content"} = Write.call(%{"path" => "a"}, ctx)
  end

  test "exposes a manual tool with string-keyed schema" do
    spec = Write.spec()
    assert spec.name == "write"
    assert spec.function == nil
    assert spec.parameters["required"] == ["path", "content"]
  end

  test "is registered at startup" do
    assert {:ok, %Yach.Tool.Entry{dispatch: {Write, :call, []}}} =
             Yach.Tool.Registry.lookup("write")
  end
end
