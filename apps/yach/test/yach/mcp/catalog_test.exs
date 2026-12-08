defmodule Yach.MCP.CatalogTest do
  use Yach.DataCase, async: false
  use Yach.MCPCase

  @moduletag :tmp_dir

  alias Yach.MCP.Catalog
  alias Yach.ProjectTrust
  alias Yach.Store

  @start [:yach, :mcp, :server, :start]
  @stop [:yach, :mcp, :server, :stop]
  @refresh [:yach, :mcp, :catalog, :refresh]

  @tools [
    %{
      "name" => "echo",
      "description" => "Echoes the given text back\nsecond line",
      "inputSchema" => %{"type" => "object", "properties" => %{"text" => %{"type" => "string"}}},
      "annotations" => %{"readOnlyHint" => true}
    },
    %{"name" => "destroy", "description" => "Destroys something"},
    %{
      "name" => "safe_write",
      "description" => "Writes without destroying",
      "annotations" => %{"destructiveHint" => false}
    },
    %{"name" => "dotted.name", "description" => "Has a dot"}
  ]

  setup %{tmp_dir: tmp} do
    home = Path.join(tmp, "home")
    cwd = Path.join(tmp, "project")
    File.mkdir_p!(home)
    File.mkdir_p!(cwd)
    start_catalog!(home)
    forward_telemetry([@start, @stop, @refresh])
    %{home: home, cwd: cwd}
  end

  defp fake(opts \\ "", id \\ "fake", extra_args \\ []) do
    ~s|#{id}: [transport: {:stdio, command: "elixir", args: #{inspect([fake_script() | extra_args])}}#{opts}]|
  end

  defp dormant(id, opts \\ "") do
    ~s|#{id}: [transport: {:stdio, command: "elixir", env: %{"X" => {:env, "YACH_MCP_NEVER_SET"}}}#{opts}]|
  end

  defp mcp_names(scope), do: Enum.map(Yach.Tool.Registry.list_owned(scope, "mcp"), & &1.spec.name)
  defp tool_names(cwd), do: Enum.map(Yach.Plugins.entries(cwd).tools, & &1.spec.name)

  test "reload registers the proxy at once, probes in the background and later starts from cache",
       %{home: home, cwd: cwd} do
    write_mcp_exs(home, fake(~s|, direct_tools: ["echo"]|, "fake", ["--slow-init", "300"]))

    {elapsed, :ok} = :timer.tc(fn -> Catalog.reload(cwd) end, :millisecond)
    assert elapsed < 100
    assert mcp_names("global") == ["mcp"]

    await(fn -> "fake__echo" in tool_names(cwd) end)

    assert_received {:telemetry, @refresh,
                     %{scope_key: "global", server_id: "fake", tool_count: 8}}

    assert [%{server_id: "fake", tools: tools}] = Store.list_mcp_catalogs(["global"])
    assert length(tools) == 8
    assert_receive {:telemetry, @stop, %{reason: :probe}}, 2_000

    pid = GenServer.whereis(Catalog)
    GenServer.stop(pid)
    start_catalog!(home)
    flush_telemetry()

    :ok = Catalog.reload(cwd)
    assert "fake__echo" in tool_names(cwd)
    refute_receive {:telemetry, @start, _}, 300
  end

  test "a changed declaration drops the cache and probes again", %{home: home, cwd: cwd} do
    write_mcp_exs(home, fake())
    :ok = Catalog.reload(cwd)
    await(fn -> Store.list_mcp_catalogs(["global"]) != [] end)
    [%{config_digest: first}] = Store.list_mcp_catalogs(["global"])

    write_mcp_exs(home, fake("", "fake", ["--slow-init", "0"]))
    :ok = Catalog.reload(cwd)

    await(fn ->
      match?([%{config_digest: digest}] when digest != first, Store.list_mcp_catalogs(["global"]))
    end)
  end

  test "a changed declaration keeps the old tools searchable until the new catalog arrives",
       %{home: home, cwd: cwd} do
    write_mcp_exs(home, dormant("fake"))
    :ok = Catalog.reload(cwd)
    put_catalog("global", "fake", @tools, %{})

    write_mcp_exs(home, dormant("fake", ", call_timeout: 1_000"))
    :ok = Catalog.reload(cwd)

    assert [%{name: "fake__echo"}] = Catalog.search(["global"], "echo")
    assert [%{listed: true, tool_count: 0}] = Catalog.servers(["global"])

    assert {:ok, %{spec: %{parameters: %{"properties" => _}}}} =
             Catalog.describe(["global"], "fake__echo")

    assert Catalog.policy(cwd, "fake__echo") == :confirm

    put_catalog("global", "fake", [%{"name" => "fresh"}], %{})
    assert Catalog.search(["global"], "echo") == []
    assert [%{name: "fake__fresh"}] = Catalog.search(["global"], "")
  end

  test "a cached row from an older declaration is searchable after a restart",
       %{home: home, cwd: cwd} do
    write_mcp_exs(home, dormant("fake"))
    :ok = Catalog.reload(cwd)
    put_catalog("global", "fake", @tools, %{})

    GenServer.stop(GenServer.whereis(Catalog))
    start_catalog!(home)
    write_mcp_exs(home, dormant("fake", ", call_timeout: 1_000"))
    :ok = Catalog.reload(cwd)

    assert [%{name: "fake__echo"}] = Catalog.search(["global"], "echo")
  end

  test "removing every server unregisters the proxy and direct tools", %{home: home, cwd: cwd} do
    write_mcp_exs(home, dormant("fake", ~s|, direct_tools: ["echo"]|))
    :ok = Catalog.reload(cwd)
    put_catalog("global", "fake", @tools, %{})
    assert Enum.sort(mcp_names("global")) == ["fake__echo", "mcp"]

    write_mcp_exs(home, "")
    :ok = Catalog.reload(cwd)
    assert mcp_names("global") == []
    assert Store.list_mcp_catalogs(["global"]) == []
  end

  test "a project .mcp.json loads only once the project is trusted", %{cwd: cwd} do
    File.write!(
      Path.join(cwd, ".mcp.json"),
      JSON.encode!(%{
        "mcpServers" => %{
          "proj" => %{"command" => "x", "env" => %{"X" => "${YACH_MCP_NEVER_SET}"}}
        }
      })
    )

    :ok = Catalog.reload(cwd)
    assert Catalog.servers(Yach.ProjectTrust.scope_keys(cwd)) == []

    :ok = ProjectTrust.grant(cwd)
    :ok = Catalog.reload(cwd)

    await(fn ->
      match?(
        [%{id: "proj", scope: :project, status: :failed}],
        Catalog.servers(Yach.ProjectTrust.scope_keys(cwd))
      )
    end)
  end

  test "a project server shadows a global one with the same id", %{home: home, cwd: cwd} do
    write_mcp_exs(home, dormant("same"))
    write_mcp_exs(cwd, dormant("same"))
    :ok = ProjectTrust.grant(cwd)
    :ok = Catalog.reload(cwd)

    put_catalog("global", "same", [%{"name" => "global_only"}], %{})
    put_catalog(ProjectTrust.scope_key(cwd), "same", [%{"name" => "project_only"}], %{})

    assert [%{name: "same__project_only"}] = Catalog.search(Yach.ProjectTrust.scope_keys(cwd), "")
  end

  test "direct tools that are missing or not provider-legal are reported, not registered",
       %{home: home, cwd: cwd} do
    write_mcp_exs(home, dormant("fake", ~s|, direct_tools: ["missing", "dotted.name", "echo"]|))
    :ok = Catalog.reload(cwd)
    put_catalog("global", "fake", @tools, %{})

    assert Enum.sort(mcp_names("global")) == ["fake__echo", "mcp"]
    assert [%{warnings: warnings, tool_count: 4}] = Catalog.servers(["global"])
    assert Enum.any?(warnings, &(&1 =~ "missing"))
    assert Enum.any?(warnings, &(&1 =~ "dotted.name"))
  end

  test "search matches words, regexes and everything", %{home: home, cwd: cwd} do
    write_mcp_exs(home, dormant("fake"))
    :ok = Catalog.reload(cwd)
    put_catalog("global", "fake", @tools, %{})
    names = fn query -> Enum.map(Catalog.search(["global"], query), & &1.name) end

    assert names.("WRITES destroying") == ["fake__safe_write"]
    assert names.("/destroy|safe/") == ["fake__destroy", "fake__safe_write"]
    assert names.("/(/") == []
    assert length(names.("  ")) == 4

    assert [%{name: "fake__echo", server: "fake", summary: "Echoes the given text back"}] =
             Catalog.search(["global"], "echo")
  end

  test "describe and entry expose the catalog tool with its dispatch", %{home: home, cwd: cwd} do
    write_mcp_exs(home, dormant("fake"))
    :ok = Catalog.reload(cwd)
    put_catalog("global", "fake", @tools, %{})

    assert {:ok,
            %{
              spec: %{name: "fake__echo", parameters: %{"properties" => _}},
              annotations: %{"readOnlyHint" => true}
            }} =
             Catalog.describe(["global"], "fake__echo")

    assert {:ok, %{dispatch: {Yach.MCP, :call_tool, ["global", "fake", "echo"]}}} =
             Catalog.entry(["global"], "fake__echo")

    assert Catalog.entry(["global"], "fake__nope") == :error
    assert Catalog.describe(["global"], "other__echo") == :error
  end

  test "policy follows annotations and the confirm override", %{home: home, cwd: cwd} do
    write_mcp_exs(
      home,
      Enum.join(
        [dormant("fake"), dormant("all", ", confirm: :all"), dormant("none", ", confirm: :none")],
        ", "
      )
    )

    :ok = Catalog.reload(cwd)
    for id <- ["fake", "all", "none"], do: put_catalog("global", id, @tools, %{})

    assert Catalog.policy(cwd, "fake__echo") == :pass
    assert Catalog.policy(cwd, "fake__destroy") == :confirm
    assert Catalog.policy(cwd, "fake__safe_write") == :pass
    assert Catalog.policy(cwd, "all__echo") == :confirm
    assert Catalog.policy(cwd, "none__destroy") == :pass
    assert Catalog.policy(cwd, "read") == :not_mcp
  end

  test "reconnect restarts a known server and rejects an unknown one", %{home: home, cwd: cwd} do
    write_mcp_exs(home, fake(", lifecycle: :keep_alive"))
    :ok = Catalog.reload(cwd)
    await(fn -> Store.list_mcp_catalogs(["global"]) != [] end)
    flush_telemetry()

    assert Catalog.reconnect(cwd, "nope") == {:error, "unknown server"}
    assert Catalog.reconnect(cwd, "fake") == :ok
    assert_receive {:telemetry, @stop, %{reason: :reconnect}}, 1_000
    assert_receive {:telemetry, @start, %{reason: :probe}}, 1_000
  end

  test "refresh re-reads a server's tools and keeps the cached ones meanwhile",
       %{home: home, cwd: cwd} do
    write_mcp_exs(home, fake(", lifecycle: :keep_alive") <> ", " <> dormant("off"))
    :ok = Catalog.reload(cwd)
    await(fn -> Enum.any?(Store.list_mcp_catalogs(["global"]), &(&1.server_id == "fake")) end)
    :ok = Catalog.set_server_enabled(cwd, "off", false)
    flush_catalog()
    flush_telemetry()

    assert Catalog.refresh(cwd, "nope") == {:error, "unknown server"}
    assert Catalog.refresh(cwd, "off") == {:error, "server is disabled"}
    assert Catalog.refresh(cwd, "fake") == :ok
    assert [_ | _] = Catalog.search(["global"], "echo")
    assert_receive {:telemetry, @stop, %{reason: :refresh}}, 1_000
    assert_receive {:telemetry, @start, %{reason: :probe}}, 1_000
    assert_receive {:telemetry, @refresh, %{server_id: "fake"}}, 5_000
    flush_catalog()
  end

  test "a disabled tool is hidden, unresolvable, unregistered and persisted", %{
    home: home,
    cwd: cwd
  } do
    write_mcp_exs(home, dormant("fake", ~s|, direct_tools: ["echo"]|))
    :ok = Catalog.reload(cwd)
    put_catalog("global", "fake", @tools, %{})
    assert "fake__echo" in mcp_names("global")

    assert Catalog.set_tool_enabled(cwd, "nope", "echo", false) == {:error, "unknown server"}
    assert Catalog.set_tool_enabled(cwd, "fake", "echo", false) == :ok

    assert [
             %{name: "destroy", enabled: true},
             %{name: "dotted.name"},
             %{name: "echo", enabled: false} | _
           ] =
             Catalog.tools(["global"], "fake")

    assert Catalog.search(["global"], "echo") == []
    assert Catalog.entry(["global"], "fake__echo") == :error
    refute "fake__echo" in mcp_names("global")
    assert [%{tool_count: 4, disabled_count: 1, warnings: []}] = Catalog.servers(["global"])
    assert Store.list_mcp_disabled_tools(["global"]) == [{"global", "fake", "echo"}]

    :ok = Catalog.reload(cwd)

    assert [%{name: "echo", enabled: false}] =
             Enum.filter(Catalog.tools(["global"], "fake"), &(&1.name == "echo"))

    assert Catalog.set_tool_enabled(cwd, "fake", "echo", true) == :ok
    assert "fake__echo" in mcp_names("global")
    assert {:ok, _entry} = Catalog.entry(["global"], "fake__echo")
    assert Store.list_mcp_disabled_tools(["global"]) == []
  end

  test "a catalog read under an older declaration is dropped", %{home: home, cwd: cwd} do
    write_mcp_exs(home, dormant("fake"))
    :ok = Catalog.reload(cwd)

    Catalog.put_catalog("global", "fake", @tools, %{}, "old-digest")
    :sys.get_state(Catalog)

    assert [%{tool_count: 0}] = Catalog.servers(["global"])
    assert Store.list_mcp_catalogs(["global"]) == []
  end

  test "repeated probe failures are reported once", %{home: home, cwd: cwd} do
    write_mcp_exs(home, dormant("fake"))
    :ok = Catalog.reload(cwd)
    await(fn -> :sys.get_state(Catalog).probing == 0 end)

    :ok = Catalog.refresh(cwd, "fake")
    await(fn -> :sys.get_state(Catalog).probing == 0 end)

    [%{warnings: warnings}] = Catalog.servers(["global"])
    assert Enum.count(warnings, &(&1 =~ "probe failed")) == 1
  end

  test "a call to a tool disabled after the turn's snapshot is refused", %{
    home: home,
    cwd: cwd
  } do
    write_mcp_exs(home, dormant("fake", ~s|, direct_tools: ["echo"]|))
    :ok = Catalog.reload(cwd)
    put_catalog("global", "fake", @tools, %{})
    ctx = %{deadline_ms: System.monotonic_time(:millisecond) + 5_000}

    :ok = Catalog.set_tool_enabled(cwd, "fake", "echo", false)

    assert {:error, %Yach.Error.Tool.Failed{reason: "tool is disabled"}} =
             Yach.MCP.call_tool("global", "fake", "echo", %{}, ctx)

    :ok = Catalog.set_server_enabled(cwd, "fake", false)

    assert {:error, %Yach.Error.Tool.Failed{reason: "server is disabled"}} =
             Yach.MCP.call_tool("global", "fake", "destroy", %{}, ctx)
  end

  test "toggles live in memory once a scope exists and load from storage on a new one", %{
    home: home,
    cwd: cwd
  } do
    write_mcp_exs(home, dormant("fake", ~s|, direct_tools: ["echo"]|))
    :ok = Catalog.reload(cwd)
    put_catalog("global", "fake", @tools, %{})
    :ok = Catalog.set_tool_enabled(cwd, "fake", "echo", false)
    :ok = Catalog.set_server_enabled(cwd, "fake", false)

    Store.set_mcp_tool_enabled("global", "fake", "echo", true)
    Store.set_mcp_server_enabled("global", "fake", true)
    :ok = Catalog.reload(cwd)
    assert [%{enabled: false, disabled_count: 1}] = Catalog.servers(["global"])

    GenServer.stop(GenServer.whereis(Catalog))
    start_catalog!(home)
    :ok = Catalog.reload(cwd)
    assert [%{enabled: true, disabled_count: 0}] = Catalog.servers(["global"])
  end

  test "a disabled server stays listed but stops, hides its tools and is not probed", %{
    home: home,
    cwd: cwd
  } do
    write_mcp_exs(home, fake(~s|, lifecycle: :keep_alive, direct_tools: ["echo"]|))
    :ok = Catalog.reload(cwd)
    await(fn -> Store.list_mcp_catalogs(["global"]) != [] end)
    assert_receive {:telemetry, @start, _}, 5_000
    flush_telemetry()

    assert Catalog.set_server_enabled(cwd, "nope", false) == {:error, "unknown server"}
    assert Catalog.set_server_enabled(cwd, "fake", false) == :ok
    assert_receive {:telemetry, @stop, %{reason: :disabled}}, 1_000

    assert [%{enabled: false, tool_count: count}] = Catalog.servers(["global"])
    assert count > 0
    assert Catalog.search(["global"], "") == []
    assert Catalog.entry(["global"], "fake__echo") == :error
    assert mcp_names("global") == ["mcp"]
    assert Store.list_mcp_disabled_servers(["global"]) == [{"global", "fake"}]

    :ok = Catalog.reload(cwd)
    refute_receive {:telemetry, @start, _}, 300
    assert [%{enabled: false}] = Catalog.servers(["global"])

    assert Catalog.set_server_enabled(cwd, "fake", true) == :ok
    assert_receive {:telemetry, @start, %{reason: :keep_alive}}, 5_000
    assert [%{enabled: true}] = Catalog.servers(["global"])
    assert {:ok, _entry} = Catalog.entry(["global"], "fake__echo")
    assert "fake__echo" in mcp_names("global")
  end

  test "a lifecycle override keeps a server running, idles it again and persists", %{
    home: home,
    cwd: cwd
  } do
    write_mcp_exs(home, fake(", idle_timeout: 100"))
    :ok = Catalog.reload(cwd)
    assert_receive {:telemetry, @stop, %{reason: :probe}}, 5_000
    flush_telemetry()

    assert Catalog.set_server_lifecycle(cwd, "nope", :keep_alive) == {:error, "unknown server"}
    assert Catalog.set_server_lifecycle(cwd, "fake", :keep_alive) == :ok
    assert_receive {:telemetry, @start, %{reason: :keep_alive}}, 5_000
    assert [%{lifecycle: :keep_alive}] = Catalog.servers(["global"])
    assert Store.list_mcp_server_lifecycles(["global"]) == [{"global", "fake", :keep_alive}]
    await(fn -> match?([%{status: :ready}], Catalog.servers(["global"])) end)
    refute_receive {:telemetry, @stop, _}, 300

    assert Catalog.set_server_lifecycle(cwd, "fake", :lazy) == :ok
    assert_receive {:telemetry, @stop, %{reason: :idle}}, 1_000
    assert [%{lifecycle: :lazy}] = Catalog.servers(["global"])

    :ok = Catalog.set_server_lifecycle(cwd, "fake", :keep_alive)
    assert_receive {:telemetry, @start, %{reason: :keep_alive}}, 5_000
    GenServer.stop(GenServer.whereis(Catalog))
    flush_telemetry()
    start_catalog!(home)
    :ok = Catalog.reload(cwd)
    assert_receive {:telemetry, @start, %{reason: :keep_alive}}, 5_000
    assert [%{lifecycle: :keep_alive}] = Catalog.servers(["global"])
  end

  test "a queued probe does not start a server disabled while it waited", %{
    home: home,
    cwd: cwd
  } do
    busy = for i <- 1..5, do: fake("", "busy#{i}", ["--slow-init", "1000"])
    write_mcp_exs(home, Enum.join(busy ++ [fake("", "queued")], ", "))

    :ok = Catalog.reload(cwd)
    assert Catalog.set_server_enabled(cwd, "queued", false) == :ok

    started = for _ <- 1..5, do: receive_probe_start()
    assert Enum.sort(started) == Enum.map(1..5, &"busy#{&1}")
    await(fn -> Enum.all?(1..5, &(Store.list_mcp_catalogs(["global"]) |> has?("busy#{&1}"))) end)
    refute_receive {:telemetry, @start, %{server_id: "queued"}}, 500
  end

  test "a config error keeps the previous servers and is reported on each", %{
    home: home,
    cwd: cwd
  } do
    write_mcp_exs(home, Enum.join([dormant("a"), dormant("b")], ", "))
    :ok = Catalog.reload(cwd)

    File.write!(Path.join(home, ".yach/mcp.exs"), ~s|raise "broken"|)
    :ok = Catalog.reload(cwd)

    rows = Catalog.servers(["global"])
    assert Enum.map(rows, & &1.id) == ["a", "b"]

    assert Enum.all?(rows, fn row ->
             Enum.any?(row.warnings, &String.starts_with?(&1, "config error:"))
           end)
  end

  describe "OAuth" do
    setup do
      Mimic.set_mimic_global()
      Mimic.stub(HushOsKeychain, :fetch, fn _service -> {:error, :not_found} end)
      %{url: "http://127.0.0.1:1/mcp#{System.unique_integer([:positive])}"}
    end

    defp http(id, url, extra \\ ""),
      do: ~s|#{id}: [transport: {:http, url: "#{url}"#{extra}}]|

    test "servers report auth only for http servers without their own authorization", %{
      home: home,
      cwd: cwd,
      url: url
    } do
      write_mcp_exs(
        home,
        Enum.join(
          [
            dormant("local"),
            http("keyed", url, ~s|, headers: %{"Authorization" => "Bearer x"}|),
            http("oauth", url)
          ],
          ", "
        )
      )

      :ok = Catalog.reload(cwd)
      auth = fn -> Map.new(Catalog.servers(["global"]), &{&1.id, &1.auth}) end
      assert auth.() == %{"local" => nil, "keyed" => nil, "oauth" => :signed_out}

      Mimic.stub(HushOsKeychain, :fetch, fn _service -> {:ok, "{}"} end)
      GenServer.cast(Yach.MCP.OAuth, {:known, url, true})
      assert auth.()["oauth"] == :signed_in
    end

    test "auth_target resolves the visible declaration and its client settings", %{
      home: home,
      cwd: cwd,
      url: url
    } do
      System.put_env("YACH_CATALOG_OAUTH_SECRET", "s3")
      on_exit(fn -> System.delete_env("YACH_CATALOG_OAUTH_SECRET") end)

      write_mcp_exs(
        home,
        Enum.join([http("svc", "http://127.0.0.1:1/global"), dormant("local")], ", ")
      )

      write_mcp_exs(
        cwd,
        http(
          "svc",
          url,
          ~s|, oauth: [client_id: "c", client_secret: {:env, "YACH_CATALOG_OAUTH_SECRET"}]|
        )
      )

      :ok = ProjectTrust.grant(cwd)
      :ok = Catalog.reload(cwd)

      assert Catalog.auth_target(cwd, "svc") ==
               {:ok, %{id: "svc", resource: url, client_id: "c", client_secret: "s3"}}

      assert {:error, "local does not use OAuth"} = Catalog.auth_target(cwd, "local")
      assert {:error, "unknown server nope"} = Catalog.auth_target(cwd, "nope")
    end

    test "restart_resource re-probes every enabled owner of a resource and keeps catalogs", %{
      home: home,
      cwd: cwd,
      url: url
    } do
      write_mcp_exs(
        home,
        Enum.join([http("a", url), http("off", url), http("other", url <> "x")], ", ")
      )

      write_mcp_exs(cwd, http("b", url))
      :ok = ProjectTrust.grant(cwd)
      :ok = Catalog.reload(cwd)
      :ok = Catalog.set_server_enabled(cwd, "off", false)
      put_catalog("global", "a", @tools, %{})
      Process.sleep(300)
      flush_telemetry()
      Phoenix.PubSub.subscribe(Yach.PubSub, Catalog.topic())

      :ok = Catalog.restart_resource(url)

      assert_receive {:mcp, :changed}, 1_000
      started = for _ <- 1..2, do: receive_start()
      assert Enum.sort(started) == ["a", "b"]
      refute_receive {:telemetry, @start, _}, 300
      assert %{tool_count: 4} = Enum.find(Catalog.servers(["global"]), &(&1.id == "a"))
    end

    defp receive_start do
      assert_receive {:telemetry, @start, %{server_id: id, reason: :probe}}, 2_000
      id
    end
  end

  defp receive_probe_start do
    assert_receive {:telemetry, @start, %{server_id: id, reason: :probe}}, 5_000
    id
  end

  defp has?(rows, id), do: Enum.any?(rows, &(&1.server_id == id))

  defp put_catalog(key, id, tools, info) do
    Catalog.put_catalog(key, id, tools, info, digest(key, id))
    :sys.get_state(Catalog)
  end

  defp digest(key, id),
    do: get_in(:sys.get_state(Catalog).scopes, [key, :declarations, id, :digest])

  defp flush_telemetry do
    receive do
      {:telemetry, _, _} -> flush_telemetry()
    after
      0 -> :ok
    end
  end
end
