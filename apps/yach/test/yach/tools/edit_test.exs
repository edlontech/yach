defmodule Yach.Tools.EditTest do
  use ExUnit.Case, async: true

  alias Yach.Tools.Edit

  setup %{tmp_dir: cwd} do
    path = Path.join(cwd, "a.txt")
    File.write!(path, "one\ntwo\nthree abc\nfour\n")
    %{path: path, ctx: %{session_id: "s", tool_call_id: "c", cwd: cwd}}
  end

  @moduletag :tmp_dir

  test "applies several edits against the original file and reports their lines", %{
    path: path,
    ctx: ctx
  } do
    edits = [
      %{"old_text" => "abc", "new_text" => "xyz"},
      %{"old_text" => "one", "new_text" => "1 one"},
      %{"old_text" => "four\n", "new_text" => ""}
    ]

    assert {:ok, "edited a.txt: 3 replacements (lines 1, 3, 4)\n" <> diff} =
             Edit.call(%{"path" => "a.txt", "edits" => edits}, ctx)

    assert File.read!(path) == "1 one\ntwo\nthree xyz\n"

    assert diff == """
           1   - |one
             1 + |1 one
           2 2   |two
           3   - |three abc
           4   - |four
             3 + |three xyz
           """
  end

  test "parallel edits from different sessions preserve both changes through a symlink", %{
    path: path,
    ctx: ctx
  } do
    link = Path.join(ctx.cwd, "alias.txt")
    File.ln_s!(path, link)

    tasks =
      for {file, old} <- [{"a.txt", "one"}, {link, "two"}] do
        Task.async(fn ->
          args = %{"path" => file, "old_text" => old, "new_text" => String.upcase(old)}

          receive do
            :go -> Edit.call(args, %{ctx | session_id: old})
          end
        end)
      end

    Enum.each(tasks, &send(&1.pid, :go))
    assert [{:ok, _}, {:ok, _}] = Task.await_many(tasks)
    assert File.read!(path) == "ONE\nTWO\nthree abc\nfour\n"
  end

  test "accepts a single top-level old_text/new_text pair", %{path: path, ctx: ctx} do
    args = %{"path" => "a.txt", "old_text" => "abc", "new_text" => "xyz"}
    assert {:ok, "edited a.txt: 1 replacements (lines 3)\n" <> diff} = Edit.call(args, ctx)
    assert diff =~ " - |three abc\n"
    assert diff =~ " + |three xyz\n"
    refute diff =~ "\e["
    assert File.read!(path) == "one\ntwo\nthree xyz\nfour\n"
  end

  test "rejects missing, repeated, empty and overlapping edits without touching the file", %{
    path: path,
    ctx: ctx
  } do
    edit = &Edit.call(%{"path" => "a.txt", "edits" => &1}, ctx)
    one = &[%{"old_text" => &1, "new_text" => "z"}]
    assert {:error, "edit 1: old_text not found"} = edit.(one.("nope"))

    assert {:error, "edit 1: old_text matches 2 times, must match exactly once"} =
             edit.(one.("t"))

    assert {:error, "edit 1: old_text is empty"} = edit.(one.(""))
    assert {:error, "edit 2: old_text not found"} = edit.(one.("abc") ++ one.("nope"))
    assert {:error, "edits overlap" <> _} = edit.(one.("three abc") ++ one.("abc\nfour"))
    assert {:error, "edit 1: needs old_text" <> _} = edit.([%{"old_text" => "abc"}])
    assert File.read!(path) == "one\ntwo\nthree abc\nfour\n"
  end

  test "matches literally", %{ctx: ctx} do
    edit = &Edit.call(%{"path" => "a.txt", "old_text" => &1, "new_text" => "z"}, ctx)
    assert {:error, "edit 1: old_text not found"} = edit.("a.c")
    assert {:error, "edit 1: old_text not found"} = edit.("three  abc")
  end

  test "reports file and argument errors", %{ctx: ctx} do
    assert {:error, "no such file: " <> _} =
             Edit.call(%{"path" => "missing.txt", "old_text" => "a", "new_text" => "b"}, ctx)

    assert {:error, "missing path or edits"} = Edit.call(%{"path" => "a.txt"}, ctx)
    assert {:error, "missing path or edits"} = Edit.call(%{"path" => "a.txt", "edits" => []}, ctx)
  end

  test "exposes a manual tool with string-keyed schema" do
    spec = Edit.spec()
    assert spec.name == "edit"
    assert spec.function == nil
    assert spec.parameters["required"] == ["path", "edits"]
  end

  test "is registered at startup" do
    assert {:ok, %Yach.Tool.Entry{dispatch: {Edit, :call, []}}} =
             Yach.Tool.Registry.lookup("edit")
  end
end
