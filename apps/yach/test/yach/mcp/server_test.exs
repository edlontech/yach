defmodule Yach.MCP.ServerTest do
  use Yach.DataCase, async: false
  use Yach.MCPCase

  @moduletag :tmp_dir

  alias Yach.MCP.Server

  @start [:yach, :mcp, :server, :start]
  @stop [:yach, :mcp, :server, :stop]

  setup do
    forward_telemetry([@start, @stop])
    :ok
  end

  test "ensure_ready starts the client and serves calls" do
    scope = unique_scope_key()
    server = start_owner!(fake_declaration(), scope)

    assert {:ok, client} = Server.ensure_ready(server, 5_000)
    assert_received {:telemetry, @start, %{scope_key: ^scope, server_id: "fake", reason: :call}}

    assert {:ok, %{result: %{"content" => [%{"text" => "hi"}]}}} =
             Anubis.Client.call_tool(client, "echo", %{"text" => "hi"})

    assert %{status: :ready, in_flight: 0} = Server.status(server)
  end

  test "two servers start side by side" do
    servers = [start_owner!(fake_declaration()), start_owner!(fake_declaration(id: "other"))]

    results =
      servers
      |> Enum.map(fn server -> Task.async(fn -> Server.ensure_ready(server, 5_000) end) end)
      |> Task.await_many(10_000)

    assert [{:ok, _}, {:ok, _}] = results
  end

  test "concurrent starts are coalesced into one client" do
    server = start_owner!(fake_declaration())

    [a, b] =
      [
        Task.async(fn -> Server.ensure_ready(server, 5_000) end),
        Task.async(fn -> Server.ensure_ready(server, 5_000) end)
      ]
      |> Task.await_many(10_000)

    assert {:ok, pid} = a
    assert b == {:ok, pid}
    assert_received {:telemetry, @start, _}
    refute_received {:telemetry, @start, _}
  end

  test "a caller joining a slow start still gets an answer within its own budget" do
    server = start_owner!(fake_declaration(args: ["--slow-init", "1000"]))

    first = Task.async(fn -> Server.ensure_ready(server, 5_000) end)
    wait_until(fn -> Server.status(server).status == :starting end)
    {elapsed, result} = :timer.tc(fn -> Server.ensure_ready(server, 200) end, :millisecond)

    assert {:error, %Yach.Error.Tool.Failed{}} = result
    assert elapsed < 500
    assert {:ok, _} = Task.await(first, 6_000)
  end

  test "an idle lazy server stops; a checkout holds it until checkin" do
    server = start_owner!(fake_declaration(idle_timeout: 200))

    {:ok, _} = Server.ensure_ready(server, 5_000)
    assert_receive {:telemetry, @stop, %{reason: :idle}}, 1_000
    assert %{status: :stopped} = Server.status(server)

    {:ok, _} = Server.ensure_ready(server, 5_000)
    :ok = Server.checkout(server, %{})
    refute_receive {:telemetry, @stop, _}, 400
    :ok = Server.checkin(server)
    assert_receive {:telemetry, @stop, %{reason: :idle}}, 1_000
  end

  test "a dead caller releases its checkout" do
    server = start_owner!(fake_declaration(idle_timeout: 200))
    {:ok, _} = Server.ensure_ready(server, 5_000)

    caller = spawn(fn -> Server.checkout(server, %{}) && Process.sleep(:infinity) end)
    Process.sleep(50)
    assert %{in_flight: 1} = Server.status(server)

    Process.exit(caller, :kill)
    assert_receive {:telemetry, @stop, %{reason: :idle}}, 1_000
    assert %{in_flight: 0} = Server.status(server)
  end

  test "a killed server process leaves the owner stopped and the next call starts fresh",
       %{tmp_dir: tmp} do
    pid_file = Path.join(tmp, "pid")
    server = start_owner!(fake_declaration(pid_file: pid_file))
    {:ok, first} = Server.ensure_ready(server, 5_000)

    System.cmd("kill", ["-9", File.read!(pid_file)])
    assert_receive {:telemetry, @stop, %{reason: :down}}, 2_000
    assert %{status: :stopped} = Server.status(server)

    assert {:ok, second} = Server.ensure_ready(server, 5_000)
    refute second == first
  end

  test "a missing environment variable fails the start with a readable reason" do
    server = start_owner!(fake_declaration(env: %{"X" => {:env, "YACH_TEST_MISSING"}}))

    assert {:error, %Yach.Error.Tool.Failed{reason: reason}} = Server.ensure_ready(server, 5_000)
    assert reason =~ "missing environment variable YACH_TEST_MISSING"
    assert %{status: :failed, reason: ^reason} = Server.status(server)
  end

  test "a start timeout fails and the next call retries" do
    server = start_owner!(fake_declaration(start_timeout: 1, args: ["--slow-init", "500"]))

    assert {:error, _} = Server.ensure_ready(server, 5_000)
    assert %{status: :failed} = Server.status(server)
    assert {:error, _} = Server.ensure_ready(server, 5_000)
    assert_received {:telemetry, @start, _}
    assert_received {:telemetry, @start, _}
  end

  test "a resolved header never reaches the logs" do
    System.put_env("YACH_TEST_HEADER_SECRET", "hunter3")
    on_exit(fn -> System.delete_env("YACH_TEST_HEADER_SECRET") end)

    transport =
      {:http,
       %{url: "http://127.0.0.1:9/mcp", headers: %{"X-Key" => {:env, "YACH_TEST_HEADER_SECRET"}}}}

    server = start_owner!(fake_declaration(transport: transport, start_timeout: 1_000))

    log =
      ExUnit.CaptureLog.capture_log([level: :debug], fn ->
        Server.ensure_ready(server, 1_000)
      end)

    refute log =~ "hunter3"
  end

  test "resolved secrets never enter the owner's state" do
    System.put_env("YACH_TEST_SECRET", "hunter2")
    on_exit(fn -> System.delete_env("YACH_TEST_SECRET") end)

    server = start_owner!(fake_declaration(env: %{"S" => {:env, "YACH_TEST_SECRET"}}))
    {:ok, _} = Server.ensure_ready(server, 5_000)

    state = server |> GenServer.whereis() |> :sys.get_state() |> inspect()
    assert state =~ ~s|{:env, "|
    refute state =~ "hunter2"
  end

  defp wait_until(fun) do
    unless fun.() do
      Process.sleep(10)
      wait_until(fun)
    end
  end
end
