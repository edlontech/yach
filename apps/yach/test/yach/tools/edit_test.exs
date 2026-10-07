defmodule Yach.Tools.EditTest do
  use ExUnit.Case, async: true

  alias Yach.Tools.Edit

  setup %{tmp_dir: cwd} do
    path = Path.join(cwd, "a.txt")
    File.write!(path, "one\ntwo\nthree abc\nfour\n")
    %{path: path, ctx: %{session_id: "s", tool_call_id: "c", cwd: cwd}}
  end

  @moduletag :tmp_dir

  test "replaces a unique match and reports its line", %{path: path, ctx: ctx} do
    args = %{"path" => "a.txt", "old_text" => "abc", "new_text" => "xyz"}
    assert {:ok, "replaced 1 occurrence at line 3"} = Edit.call(args, ctx)
    assert File.read!(path) == "one\ntwo\nthree xyz\nfour\n"
  end

  test "rejects missing, repeated and empty old_text without touching the file", %{
    path: path,
    ctx: ctx
  } do
    edit = &Edit.call(%{"path" => "a.txt", "old_text" => &1, "new_text" => "z"}, ctx)
    assert {:error, "old_text not found"} = edit.("nope")
    assert {:error, "old_text matches 2 times, must match exactly once"} = edit.("t")
    assert {:error, "old_text is empty"} = edit.("")
    assert File.read!(path) == "one\ntwo\nthree abc\nfour\n"
  end

  test "matches literally", %{ctx: ctx} do
    edit = &Edit.call(%{"path" => "a.txt", "old_text" => &1, "new_text" => "z"}, ctx)
    assert {:error, "old_text not found"} = edit.("a.c")
    assert {:error, "old_text not found"} = edit.("three  abc")
  end

  test "reports file and argument errors", %{ctx: ctx} do
    assert {:error, "no such file: " <> _} =
             Edit.call(%{"path" => "missing.txt", "old_text" => "a", "new_text" => "b"}, ctx)

    assert {:error, "missing path, old_text or new_text"} =
             Edit.call(%{"path" => "a.txt"}, ctx)
  end

  test "exposes a manual tool with string-keyed schema" do
    spec = Edit.spec()
    assert spec.name == "edit"
    assert spec.function == nil
    assert spec.parameters["required"] == ["path", "old_text", "new_text"]
  end

  test "is registered at startup" do
    assert {:ok, %Yach.Tool.Entry{dispatch: {Edit, :call, []}}} =
             Yach.Tool.Registry.lookup("edit")
  end
end
