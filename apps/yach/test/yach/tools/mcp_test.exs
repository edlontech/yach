defmodule Yach.Tools.MCPTest do
  use Yach.DataCase, async: false
  use Yach.MCPCase

  @moduletag :tmp_dir

  alias Yach.MCP.Catalog
  alias Yach.Tools.MCP

  setup %{tmp_dir: tmp} do
    home = Path.join(tmp, "home")
    start_catalog!(home)

    write_mcp_exs(
      home,
      ~s|fake: [transport: {:stdio, command: "elixir", env: %{"X" => {:env, "YACH_MCP_NEVER_SET"}}}]|
    )

    :ok = Catalog.reload(tmp)
    digest = get_in(:sys.get_state(Catalog).scopes, ["global", :declarations, "fake", :digest])

    Catalog.put_catalog(
      "global",
      "fake",
      [
        %{
          "name" => "echo",
          "description" => "Echoes text",
          "inputSchema" => %{"type" => "object"},
          "annotations" => %{"readOnlyHint" => true}
        }
      ],
      %{},
      digest
    )

    :sys.get_state(Yach.MCP.Catalog)
    %{context: %{cwd: tmp}}
  end

  test "exactly one action is required", %{context: context} do
    assert {:error, "exactly one of" <> _} = MCP.call(%{}, context)

    assert {:error, "exactly one of" <> _} =
             MCP.call(%{"search" => "x", "servers" => true}, context)
  end

  test "search, describe and servers render the catalog", %{context: context} do
    assert MCP.call(%{"search" => "echo"}, context) == {:ok, "fake__echo: Echoes text"}
    assert MCP.call(%{"search" => "zzz"}, context) == {:ok, "no tools match"}

    assert {:ok, described} = MCP.call(%{"describe" => "fake__echo"}, context)
    assert described =~ "fake__echo\nEchoes text\n"
    assert described =~ ~s|annotations: {"readOnlyHint":true}|
    assert described =~ ~s|parameters: {"type":"object"}|
    assert MCP.call(%{"describe" => "fake__nope"}, context) == {:error, "unknown tool fake__nope"}

    assert {:ok, servers} = MCP.call(%{"servers" => true}, context)
    assert servers =~ ~r/^fake \(global\): \w+, 1 tools$/
  end

  test "servers tells the model which server needs a sign-in", %{context: context} do
    Mimic.stub(Yach.MCP.Catalog, :servers, fn _keys ->
      [%{id: "linear", scope: :global, status: :needs_auth, tool_count: 3}]
    end)

    assert MCP.call(%{"servers" => true}, context) ==
             {:ok, "linear (global): needs sign-in (run /mcp login linear), 3 tools"}
  end

  test "search names enabled servers whose tools are not listed yet", %{
    context: context,
    tmp_dir: tmp
  } do
    never_set = ~s|env: %{"X" => {:env, "YACH_MCP_NEVER_SET"}}|

    write_mcp_exs(
      Path.join(tmp, "home"),
      ~s|fake: [transport: {:stdio, command: "elixir", #{never_set}}], | <>
        ~s|cold: [transport: {:stdio, command: "elixir", #{never_set}}], | <>
        ~s|off: [transport: {:stdio, command: "elixir", #{never_set}}]|
    )

    :ok = Catalog.reload(tmp)
    :ok = Catalog.set_server_enabled(tmp, "off", false)

    assert {:ok, text} = MCP.call(%{"search" => "echo"}, context)

    assert text ==
             "fake__echo: Echoes text\n" <>
               "not searchable until started: cold. " <>
               "Any call to <server>__<tool> starts the server and lists its tools."

    assert {:ok, "no tools match\nnot searchable until started: cold." <> _} =
             MCP.call(%{"search" => "zzz"}, context)
  end

  test "servers tells idle apart from disabled", %{context: context} do
    Mimic.stub(Yach.MCP.Catalog, :servers, fn _keys ->
      [
        %{id: "idle", scope: :global, enabled: true, status: :stopped, tool_count: 1},
        %{id: "off", scope: :global, enabled: false, status: :stopped, tool_count: 2},
        %{id: "up", scope: :project, enabled: true, status: :ready, tool_count: 3}
      ]
    end)

    assert MCP.call(%{"servers" => true}, context) ==
             {:ok,
              "idle (global): idle, 1 tools\noff (global): disabled, 2 tools\nup (project): running, 3 tools"}
  end

  test "a call action never runs here", %{context: context} do
    assert MCP.call(%{"call" => "fake__echo", "args" => %{}}, context) ==
             {:error, "unresolved proxy call"}
  end
end
