defmodule Yach.MCP.ProxyTest do
  use Yach.DataCase, async: false
  use Yach.MCPCase

  @moduletag :tmp_dir

  alias Yach.Error.Tool.Failed
  alias Yach.Error.Tool.UnknownTool
  alias Yach.MCP.Catalog
  alias Yach.MCP.Proxy
  alias Yach.Tool.Entry

  setup %{tmp_dir: tmp} do
    home = Path.join(tmp, "home")
    start_catalog!(home)

    write_mcp_exs(
      home,
      ~s|fake: [transport: {:stdio, command: "x", env: %{"X" => {:env, "YACH_MCP_NEVER_SET"}}}]|
    )

    :ok = Catalog.reload(tmp)
    digest = get_in(:sys.get_state(Catalog).scopes, ["global", :declarations, "fake", :digest])
    Catalog.put_catalog("global", "fake", [%{"name" => "echo"}], %{}, digest)
    :sys.get_state(Yach.MCP.Catalog)

    read = Entry.from_module(Yach.Tools.Read)
    proxy = Entry.from_module(Yach.Tools.MCP)
    %{snapshot: %{scope_keys: ["global"], tools: [read, proxy]}, read: read, proxy: proxy}
  end

  defp call(name, arguments), do: %{id: "c1", name: name, arguments: arguments}

  test "plain and non-call proxy calls resolve to their snapshot entry", ctx do
    plain = call("read", %{"path" => "x"})
    assert Proxy.resolve(plain, ctx.snapshot) == {:ok, plain, ctx.read}

    search = call("mcp", %{"search" => "echo"})
    assert Proxy.resolve(search, ctx.snapshot) == {:ok, search, ctx.proxy}

    assert Proxy.resolve(call("nope", %{}), ctx.snapshot) ==
             {:error, %UnknownTool{name: "nope"}}
  end

  test "a proxy call becomes the inner tool with its args", ctx do
    assert {:ok, %{id: "c1", name: "fake__echo", arguments: %{"text" => "hi"}}, entry} =
             Proxy.resolve(
               call("mcp", %{"call" => "fake__echo", "args" => %{"text" => "hi"}}),
               ctx.snapshot
             )

    assert entry.dispatch == {Yach.MCP, :call_tool, ["global", "fake", "echo"]}

    assert {:ok, %{arguments: %{}}, _entry} =
             Proxy.resolve(call("mcp", %{"call" => "fake__echo"}), ctx.snapshot)
  end

  test "bad args and unknown inner tools fail before any hook runs", ctx do
    assert {:error, %Failed{name: "mcp"}} =
             Proxy.resolve(call("mcp", %{"call" => "fake__echo", "args" => "text"}), ctx.snapshot)

    assert Proxy.resolve(call("mcp", %{"call" => "fake__nope"}), ctx.snapshot) ==
             {:error, %UnknownTool{name: "fake__nope"}}
  end

  test "a2a sends and cancels become a2a__<agent>; other actions stay a2a", ctx do
    a2a = Entry.from_module(Yach.Tools.A2A)
    snapshot = %{ctx.snapshot | tools: ctx.snapshot.tools ++ [a2a]}

    for action <- ["send", "cancel"] do
      args = %{"action" => action, "agent" => "research", "message" => "hi"}

      assert {:ok, %{name: "a2a__research", arguments: ^args}, ^a2a} =
               Proxy.resolve(call("a2a", args), snapshot)
    end

    for action <- ["list", "card", "get"] do
      plain = call("a2a", %{"action" => action, "agent" => "research"})
      assert Proxy.resolve(plain, snapshot) == {:ok, plain, a2a}
    end

    for bad <- [%{"agent" => "x__y z"}, %{"agent" => ""}, %{}, %{"agent" => 7}] do
      assert {:error, %Failed{name: "a2a"}} =
               Proxy.resolve(call("a2a", Map.put(bad, "action", "send")), snapshot)
    end

    assert {:error, %UnknownTool{name: "a2a"}} =
             Proxy.resolve(
               call("a2a", %{"action" => "send", "agent" => "research"}),
               ctx.snapshot
             )
  end
end
