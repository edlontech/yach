defmodule Yach.Tools.CodemodeTest do
  use ExUnit.Case, async: true

  alias Yach.Tools.Codemode

  defmodule Server do
    @moduledoc "Stands in for the session server: answers nested tool calls and records them."
    use GenServer

    def start_link(test), do: GenServer.start_link(__MODULE__, test)

    @impl true
    def init(test), do: {:ok, test}

    @impl true
    def handle_call({:nested_tool, parent, name, args}, _from, test) do
      send(test, {:nested, parent, name, args})

      reply =
        case name do
          "fail" -> {:error, "tool exploded"}
          "slow" -> Process.sleep(200) && {:ok, "late"}
          _ -> {:ok, "#{name}:#{inspect(args)}"}
        end

      {:reply, reply, test}
    end
  end

  setup do
    {:ok, server} = Server.start_link(self())

    ctx = %{
      session_id: "s",
      tool_call_id: "call_1",
      cwd: ".",
      server: server,
      deadline_ms: System.monotonic_time(:millisecond) + 5_000
    }

    %{ctx: ctx}
  end

  test "returns stdout and the last value; nested calls reach the server", %{ctx: ctx} do
    code = ~S"""
    IO.puts("start")
    text = Tools.call("read", %{"path" => "mix.exs"})
    String.length(text)
    """

    assert {:ok, out} = Codemode.call(%{"code" => code}, ctx)
    assert out == "start\n=> 27"
    assert_receive {:nested, "call_1", "read", %{"path" => "mix.exs"}}
  end

  test "a failing nested call fails the script with the tool's error", %{ctx: ctx} do
    assert {:error, message} = Codemode.call(%{"code" => ~S|Tools.call("fail", %{})|}, ctx)
    assert message =~ "Script failed"
    assert message =~ "tool exploded"
  end

  test "try_call/2 returns the tool's result or error and the script goes on", %{ctx: ctx} do
    code = ~S"""
    {:error, reason} = Tools.try_call("fail", %{})
    {:ok, text} = Tools.try_call("read", %{"path" => "a"})
    {reason, text}
    """

    assert {:ok, out} = Codemode.call(%{"code" => code}, ctx)
    assert out == ~S|=> {"tool exploded", "read:%{\"path\" => \"a\"}"}|
  end

  test "allows the Path functions that only handle strings", %{ctx: ctx} do
    code = ~S|{Path.basename("lib/a.ex", ".ex"), Path.extname("a.ex"), Path.join("lib", "b.ex")}|
    assert Codemode.call(%{"code" => code}, ctx) == {:ok, ~S|=> {"a", ".ex", "lib/b.ex"}|}

    assert {:error, message} = Codemode.call(%{"code" => ~S|Path.expand("~")|}, ctx)
    assert message =~ "Path.expand/1 is restricted"
  end

  test "many/1 runs calls concurrently and keeps order and partial results", %{ctx: ctx} do
    code = ~S"""
    Tools.many([{"slow", %{}}, {"fail", %{}}, {"read", %{"path" => "a"}}])
    """

    started = System.monotonic_time(:millisecond)
    assert {:ok, out} = Codemode.call(%{"code" => code}, ctx)
    assert out == ~S|=> [ok: "late", error: "tool exploded", ok: "read:%{\"path\" => \"a\"}"]|
    assert System.monotonic_time(:millisecond) - started < 1_000
  end

  test "rejects atom-keyed arguments with a hint", %{ctx: ctx} do
    assert {:error, message} =
             Codemode.call(%{"code" => ~S|Tools.call("read", %{path: "x"})|}, ctx)

    assert message =~ "string keys"
    refute_receive {:nested, _, _, _}
  end

  test "restricted functions and bad code report the sandbox error", %{ctx: ctx} do
    assert {:error, message} = Codemode.call(%{"code" => ~S|File.read!("mix.exs")|}, ctx)
    assert message =~ "File.read!/1 is restricted"
    assert {:error, message} = Codemode.call(%{"code" => "]["}, ctx)
    assert message =~ "Script failed"
  end

  test "a compile error names the script's own line", %{ctx: ctx} do
    assert {:error, message} = Codemode.call(%{"code" => "x = 1\nmissing + x"}, ctx)
    assert message =~ ~S|undefined variable "missing"|
    assert message =~ "nofile:2"
  end

  test "marks shortened last values, not literal ellipses or printed text", %{ctx: ctx} do
    for code <- [
          ~S|String.duplicate("x", 6000)|,
          ~S|Enum.to_list(1..2000)|,
          ~S|%{"data" => [String.duplicate("é", 6000)]}|
        ] do
      assert {:ok, out} = Codemode.call(%{"code" => code}, ctx)
      assert out =~ "[last value abbreviated"
    end

    assert {:ok, out} = Codemode.call(%{"code" => ~S|IO.puts("..."); ["a, ...]", "..."]|}, ctx)
    assert out == "...\n=> [\"a, ...]\", \"...\"]"
  end

  test "a single oversized last value cannot bypass the output limit", %{ctx: ctx} do
    code = ~S|List.duplicate(String.duplicate("é", 1000), 40)|
    assert {:ok, out} = Codemode.call(%{"code" => code}, ctx)
    assert byte_size(out) < 50_000
    assert String.valid?(out)
    assert out =~ "[output truncated"
  end

  test "keeps only the tail of long output", %{ctx: ctx} do
    assert {:ok, out} = Codemode.call(%{"code" => "Enum.each(1..2500, &IO.puts/1)"}, ctx)
    assert String.starts_with?(out, "[output truncated: showing last 2000 of 2501 lines]\n502\n")
  end

  test "exposes a manual tool with string-keyed schema" do
    spec = Codemode.spec()
    assert spec.name == "codemode"
    assert spec.parameters["required"] == ["code"]
    assert spec.description =~ "Tools.call"
  end
end
