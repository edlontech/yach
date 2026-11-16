defmodule Yach.MCPTest do
  use Yach.DataCase, async: false
  use Yach.MCPCase

  @moduletag :tmp_dir

  alias Yach.Error.Tool.Failed
  alias Yach.MCP.Catalog
  alias Yach.MCP.Server

  setup %{tmp_dir: tmp} do
    home = Path.join(tmp, "home")
    start_catalog!(home)
    pid_file = Path.join(tmp, "pid")

    write_mcp_exs(
      home,
      ~s|fake: [transport: {:stdio, command: "elixir", args: #{inspect([fake_script(), "--pid-file", pid_file])}}]|
    )

    :ok = Catalog.reload(tmp)
    forward_telemetry([[:yach, :mcp, :call, :stop]])
    %{server: Server.name("global", "fake")}
  end

  defp context(ms \\ 10_000),
    do: %{
      session_id: "s",
      cwd: "/",
      tool_call_id: "c",
      deadline_ms: System.monotonic_time(:millisecond) + ms
    }

  defp call(tool, args, ctx \\ context()),
    do: Yach.MCP.call_tool("global", "fake", tool, args, ctx)

  test "a call starts the server, returns its text and reports telemetry", %{server: server} do
    assert call("echo", %{"text" => "hi"}) == {:ok, "hi"}
    assert %{status: :ready, in_flight: 0} = Server.status(server)
    assert_received {:telemetry, [:yach, :mcp, :call, :stop], %{tool: "echo", outcome: :ok}}
    refute_received {:telemetry, [:yach, :mcp, :call, :stop], %{tool: "echo"}}

    assert {:error, %Failed{name: "fake__fail", reason: "it failed"}} = call("fail", %{})
    assert_received {:telemetry, [:yach, :mcp, :call, :stop], %{tool: "fail", outcome: :error}}

    assert {:ok, "[image image/png, 0 kB; shown after the tool results]",
            [%Sycophant.Message.Content.Image{media_type: "image/png", data: "iVBOR" <> _}]} =
             call("image", %{})
  end

  test "the session deadline caps the call", %{server: server} do
    {:ok, _} = call("echo", %{"text" => "warm"})

    {elapsed, result} =
      :timer.tc(fn -> call("slow", %{"ms" => 500}, context(100)) end, :millisecond)

    assert {:error, %Yach.Error.Tool.Timeout{timeout: timeout}} = result
    assert is_integer(timeout) and timeout <= 100
    assert elapsed < 300
    assert %{in_flight: 0} = Server.status(server)
  end

  test "a server that dies mid-call fails the call and the next one starts fresh" do
    assert {:error, %Failed{name: "fake__crash"}} = call("crash", %{})
    assert call("echo", %{"text" => "again"}) == {:ok, "again"}

    flush_catalog()
  end
end
