defmodule Yach.Tools.ReadRangesTest do
  use ExUnit.Case, async: true

  alias Yach.Tools.Read

  @moduletag :tmp_dir

  setup %{tmp_dir: cwd} do
    File.write!(Path.join(cwd, "a.txt"), "first\nsecond\n\nfourth\nfifth")
    %{ctx: %{session_id: "s", tool_call_id: "c", cwd: cwd}}
  end

  test "ordinary reads can show absolute line numbers without changing pagination", %{ctx: ctx} do
    args = %{"path" => "a.txt", "offset" => 2, "limit" => 2}

    assert {:ok, "2: second\n3: \n\n[lines 2-3 of 5; continue with offset=4]"} =
             Read.call(Map.put(args, "line_numbers", true), ctx)

    assert {:ok, "second\n\n\n[lines 2-3 of 5; continue with offset=4]"} =
             Read.call(Map.put(args, "line_numbers", false), ctx)

    assert {:error, _} = Read.call(Map.put(args, "line_numbers", "true"), ctx)
  end

  test "reads inclusive ranges in separate blocks, with optional absolute numbers", %{ctx: ctx} do
    args = %{
      "path" => "a.txt",
      "ranges" => [%{"start" => 2, "end" => 3}, %{"start" => 5, "end" => 5}]
    }

    assert {:ok, "[lines 2-3]\nsecond\n\n\n[lines 5-5]\nfifth"} = Read.call(args, ctx)

    assert {:ok, "[lines 2-3]\n2: second\n3: \n\n[lines 5-5]\n5: fifth"} =
             Read.call(Map.put(args, "line_numbers", true), ctx)
  end

  test "rejects malformed, unordered, overlapping, and mixed range requests", %{ctx: ctx} do
    range = %{"start" => 1, "end" => 2}

    for ranges <- [
          nil,
          range,
          [],
          [%{"start" => 1}],
          [%{"start" => 0, "end" => 2}],
          [%{"start" => 1, "end" => 2.5}],
          [%{"start" => 2, "end" => 1}],
          [range, %{"start" => 2, "end" => 3}],
          [%{"start" => 4, "end" => 5}, range]
        ] do
      assert {:error, _} = Read.call(%{"path" => "a.txt", "ranges" => ranges}, ctx)
    end

    for {key, value} <- [{"offset", 1}, {"limit", 0}] do
      assert {:error, _} = Read.call(%{"path" => "a.txt", "ranges" => [range], key => value}, ctx)
    end
  end

  test "clips a range at EOF but rejects one that starts past EOF", %{ctx: ctx} do
    assert {:ok, "[lines 5-5]\nfifth"} =
             Read.call(%{"path" => "a.txt", "ranges" => [%{"start" => 5, "end" => 10}]}, ctx)

    assert {:error, "range start 6 is past" <> _} =
             Read.call(%{"path" => "a.txt", "ranges" => [%{"start" => 6, "end" => 10}]}, ctx)
  end

  test "shares the line budget across ranges and identifies the first omitted line", %{
    tmp_dir: cwd,
    ctx: ctx
  } do
    File.write!(Path.join(cwd, "long.txt"), Enum.map_join(1..2500, "", &"l#{&1}\n"))

    assert {:ok, out} =
             Read.call(
               %{
                 "path" => "long.txt",
                 "ranges" => [%{"start" => 1, "end" => 1500}, %{"start" => 2000, "end" => 2500}]
               },
               ctx
             )

    assert out =~ "l1500\n\n[lines 2000-2500]\nl2000\n"

    assert String.ends_with?(
             out,
             "l2496\n\n[ranges truncated by output limits; first omitted line 2497]"
           )

    refute out =~ "l2497\n"
  end

  test "shares the byte budget across ranges, including line number prefixes", %{
    tmp_dir: cwd,
    ctx: ctx
  } do
    first = String.duplicate("x", 24_987)
    last = String.duplicate("y", 24_987)
    File.write!(Path.join(cwd, "wide.txt"), "#{first}\nskip\n#{last}")

    args = %{
      "path" => "wide.txt",
      "ranges" => [%{"start" => 1, "end" => 1}, %{"start" => 3, "end" => 3}]
    }

    assert {:ok, "[lines 1-1]\n" <> _ = out} = Read.call(args, ctx)
    assert byte_size(out) == 50_000
    assert String.ends_with?(out, "[lines 3-3]\n#{last}")

    assert {:ok, "[lines 1-1]\n1: " <> _ = out} =
             Read.call(Map.put(args, "line_numbers", true), ctx)

    assert String.ends_with?(out, "[ranges truncated by output limits; first omitted line 3]")
    refute out =~ "[lines 3-3]"
  end
end
