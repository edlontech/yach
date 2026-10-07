defmodule Yach.PathTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    root = Path.join(tmp, "root")
    File.mkdir_p!(Path.join(root, "inner"))
    File.mkdir_p!(Path.join(tmp, "sibling"))
    File.write!(Path.join(root, "inner/file.txt"), "x")
    %{root: root, sibling: Path.join(tmp, "sibling")}
  end

  test "a plain path inside the root resolves to itself", %{root: root} do
    assert Yach.Path.resolve("inner/file.txt", root) == {:ok, Path.join(root, "inner/file.txt")}
  end

  test "a relative symlink inside the root resolves inside", %{root: root} do
    File.ln_s!("inner", Path.join(root, "link"))
    assert Yach.Path.resolve("link/file.txt", root) == {:ok, Path.join(root, "inner/file.txt")}
  end

  test "an absolute symlink to a sibling directory resolves outside", %{root: root, sibling: sib} do
    File.ln_s!(sib, Path.join(root, "out"))
    assert {:ok, resolved} = Yach.Path.resolve("out/new.txt", root)
    assert resolved == Path.join(sib, "new.txt")
    refute Yach.Path.within?(resolved, root)
  end

  test "dot-dot is applied after following the link, as the OS does", %{root: root, sibling: sib} do
    File.mkdir_p!(Path.join(sib, "dir"))
    File.ln_s!(Path.join(sib, "dir"), Path.join(root, "link"))
    assert Yach.Path.resolve("link/../escape.txt", root) == {:ok, Path.join(sib, "escape.txt")}
    assert Yach.Path.resolve("inner/./file.txt", root) == {:ok, Path.join(root, "inner/file.txt")}
  end

  test "dot-dot after a missing component still escapes visibly", %{root: root, tmp_dir: tmp} do
    assert {:ok, resolved} = Yach.Path.resolve("missing/../../escape.txt", root)
    assert resolved == Path.join(tmp, "escape.txt")
    refute Yach.Path.within?(resolved, root)
  end

  test "a symlink loop is an error", %{root: root} do
    File.ln_s!("b", Path.join(root, "a"))
    File.ln_s!("a", Path.join(root, "b"))
    assert Yach.Path.resolve("a/x", root) == {:error, :loop}
  end

  test "a missing suffix under an existing directory is appended unchanged", %{root: root} do
    assert Yach.Path.resolve("new/dir/file.txt", root) ==
             {:ok, Path.join(root, "new/dir/file.txt")}
  end

  test "within?/2 compares components, not string prefixes" do
    refute Yach.Path.within?("/tmp/roots/x", "/tmp/root")
    assert Yach.Path.within?("/tmp/root/x", "/tmp/root")
    assert Yach.Path.within?("/tmp/root", "/tmp/root")
  end
end
