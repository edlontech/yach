defmodule Yach.Tools.ReadTest do
  use ExUnit.Case, async: true

  alias Yach.Tools.Read

  @moduletag :tmp_dir

  setup %{tmp_dir: cwd}, do: %{ctx: %{session_id: "s", tool_call_id: "c", cwd: cwd}}

  test "reads relative paths and selects one-based line ranges", %{tmp_dir: cwd, ctx: ctx} do
    File.write!(Path.join(cwd, "a.txt"), "first\nsecond\nthird\n")
    assert {:ok, "first\nsecond\nthird\n"} = Read.call(%{"path" => "a.txt"}, ctx)

    assert {:ok, "second\n\n[lines 2-2 of 3; continue with offset=3]"} =
             Read.call(%{"path" => "a.txt", "offset" => 2, "limit" => 1}, ctx)

    assert {:ok, "third\n"} = Read.call(%{"path" => "a.txt", "offset" => 3}, ctx)
    assert {:error, "offset 4 is past" <> _} = Read.call(%{"path" => "a.txt", "offset" => 4}, ctx)
    assert {:error, "no such file: " <> _} = Read.call(%{"path" => "missing.txt"}, ctx)
    assert {:error, _} = Read.call(%{"path" => "a.txt", "offset" => "2"}, ctx)
    assert {:error, _} = Read.call(%{"path" => "a.txt", "limit" => -1}, ctx)
  end

  test "caps output by lines and bytes with a continuation note", %{tmp_dir: cwd, ctx: ctx} do
    File.write!(Path.join(cwd, "long.txt"), Enum.map_join(1..2500, "\n", &"l#{&1}") <> "\n")
    assert {:ok, out} = Read.call(%{"path" => "long.txt"}, ctx)
    assert String.ends_with?(out, "l2000\n\n[lines 1-2000 of 2500; continue with offset=2001]")

    File.write!(
      Path.join(cwd, "wide.txt"),
      String.duplicate(String.duplicate("x", 30_000) <> "\n", 3)
    )

    assert {:ok, out} = Read.call(%{"path" => "wide.txt"}, ctx)
    assert String.ends_with?(out, "[lines 1-1 of 3; continue with offset=2]")
  end

  test "lists directories and refuses binaries", %{tmp_dir: cwd, ctx: ctx} do
    File.mkdir_p!(Path.join(cwd, "dir/sub"))
    File.write!(Path.join(cwd, "dir/file"), "")
    File.write!(Path.join(cwd, "bin"), <<1, 0, 2>>)
    File.write!(Path.join(cwd, "empty"), "")
    assert {:ok, "file\nsub/"} = Read.call(%{"path" => "dir"}, ctx)
    assert {:ok, "(empty directory)"} = Read.call(%{"path" => "dir/sub"}, ctx)
    assert {:ok, "(empty file)"} = Read.call(%{"path" => "empty"}, ctx)
    assert {:error, "binary file: " <> _} = Read.call(%{"path" => "bin"}, ctx)
  end

  test "summarizes image files instead of refusing them as binaries", %{tmp_dir: cwd, ctx: ctx} do
    File.write!(Path.join(cwd, "shot.PNG"), <<137, 80, 78, 71, 0, 0>>)
    File.write!(Path.join(cwd, "big.png"), :binary.copy(<<0>>, 5 * 1024 * 1024 + 1))

    assert {:ok, "[image image/png, 0 kB: " <> _,
            [%Sycophant.Message.Content.Image{media_type: "image/png"}]} =
             Read.call(%{"path" => "shot.PNG"}, ctx)

    assert {:error, "image too large " <> _} = Read.call(%{"path" => "big.png"}, ctx)
    assert {:error, "no such file: " <> _} = Read.call(%{"path" => "gone.png"}, ctx)
  end

  test "exposes a manual tool with string-keyed schema" do
    spec = Read.spec()
    assert spec.function == nil
    assert spec.parameters["required"] == ["path"]
    assert Map.has_key?(spec.parameters["properties"], "offset")
  end
end
