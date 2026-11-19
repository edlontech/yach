defmodule Yach.Tools.MemoryTest do
  use ExUnit.Case, async: true

  alias Yach.Tools.Memory

  @moduletag :tmp_dir

  setup %{tmp_dir: cwd} do
    on_exit(fn -> File.rm_rf!(Yach.Memory.dir(cwd)) end)
    %{ctx: %{cwd: cwd}}
  end

  test "saves, reads and deletes by name", %{ctx: ctx} do
    save = %{
      "action" => "save",
      "name" => "tests",
      "description" => "Use Mimic",
      "type" => "decision",
      "content" => "No network in the default suite."
    }

    assert {:ok, "saved memory tests to " <> _} = Memory.call(save, ctx)
    assert {:ok, text} = Memory.call(%{"action" => "read", "name" => "tests"}, ctx)
    assert text =~ "No network in the default suite."

    assert {:ok, "deleted memory tests"} =
             Memory.call(%{"action" => "delete", "name" => "tests"}, ctx)
  end

  test "reports invalid input", %{ctx: ctx} do
    assert {:error, "type must be" <> _} =
             Memory.call(%{"action" => "save", "name" => "a", "description" => "x"}, ctx)

    assert {:error, "expected action" <> _} = Memory.call(%{"action" => "read"}, ctx)
  end
end
