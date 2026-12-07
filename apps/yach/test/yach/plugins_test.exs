defmodule Yach.PluginsTest do
  use Yach.DataCase, async: false
  import Yach.PluginCase

  @moduletag :tmp_dir

  alias Yach.Error.Plugin.Unavailable
  alias Yach.MCP.Catalog
  alias Yach.Plugin.Build
  alias Yach.Plugin.Call
  alias Yach.Plugins
  alias Yach.ProjectTrust
  alias Yach.Store
  alias Yach.Tool.Entry

  @dep_dir "/nonexistent/fixture"

  setup %{tmp_dir: cwd} do
    :ok = ProjectTrust.grant(cwd)
    File.mkdir_p!(Path.join(cwd, ".yach"))
    Plugins.subscribe(cwd)

    # Runs before the sandbox rolls back, so untrust the project to drop its
    # plugins (and their settings) from the global catalog.
    on_exit(fn ->
      ProjectTrust.revoke(cwd)
      Plugins.reload(cwd)
    end)

    %{cwd: cwd, scope: ProjectTrust.scope_key(cwd)}
  end

  defp declare(cwd, body \\ ~s|%{plugins: [{:yach_fixture, path: "#{@dep_dir}"}]}|),
    do: File.write!(Path.join(cwd, ".yach/plugins.exs"), body)

  defp install_row(scope, overrides \\ %{}) do
    {:ok, _} =
      Store.upsert_plugin_install(
        Map.merge(
          %{
            scope_key: scope,
            plugin_id: "yach_fixture",
            source: %{"dep" => inspect({:yach_fixture, path: @dep_dir})},
            artifact_digest: Path.basename(artifact!()),
            manifest: manifest!(),
            yach_version: Application.spec(:yach, :vsn) |> to_string()
          },
          overrides
        )
      )
  end

  defp status(cwd, id \\ "yach_fixture") do
    case Enum.find(Plugins.list(cwd), &(&1.id == id)) do
      nil -> nil
      entry -> entry.status
    end
  end

  defp await_status(cwd, expected), do: await(fn -> status(cwd) end, expected)

  defp halt!(node) do
    :erpc.call(node, :erlang, :halt, [])
  catch
    :error, {:erpc, :noconnection} -> :ok
  end

  defp os_pid(node), do: :erpc.call(node, :os, :getpid, [])

  test "an installed declaration boots to ready and exposes its contributions", ctx do
    declare(ctx.cwd)
    install_row(ctx.scope)
    assert :ok = Plugins.reload(ctx.cwd)
    assert await_status(ctx.cwd, :ready) == :ready
    assert_received {:plugins, :changed}

    assert {:ok, snapshot} = Plugins.snapshot(ctx.cwd)

    assert [%{plugin_id: "yach_fixture", hook_id: "policy", node: node}, %{hook_id: "slow"}] =
             snapshot.hooks

    assert Enum.any?(snapshot.tools, &(&1.spec.name == "fixture_echo"))
    assert Enum.any?(snapshot.commands, &(&1.name == "fixture_cmd"))
    assert snapshot.safety == true

    assert %Yach.Tool.Entry{} =
             entry = Enum.find(snapshot.tools, &(&1.spec.name == "fixture_echo"))

    assert Entry.call(entry, %{"text" => "x"}, %{}) == {:ok, "x"}
    assert [{"yach_fixture", dir}] = Plugins.skill_dirs(ctx.cwd)
    assert dir == Path.join([Build.artifacts_dir(home()), "fixture", "resources/0"])

    other = Path.join(ctx.cwd, "other")
    File.mkdir_p!(other)
    assert Plugins.list(other) == []
    assert {:ok, other_snapshot} = Plugins.snapshot(other)
    refute Enum.any?(other_snapshot.tools, &(&1.spec.name == "fixture_echo"))

    halt!(node)

    assert {:error, %Yach.Error.Plugin.CallbackFailed{code: "noconnection"}} =
             Call.tool(
               node,
               "tool:fixture_echo",
               "yach_fixture",
               %{"text" => "x"},
               %{}
             )

    unavailable? = fn -> match?({:error, %Unavailable{}}, Plugins.snapshot(ctx.cwd)) end
    assert await(unavailable?, true) == true
    assert await_status(ctx.cwd, :ready) == :ready
  end

  test "a plugin with skills built by Build boots and exposes its copied skills", ctx do
    source = Path.join(ctx.cwd, "fixture_src")
    File.mkdir_p!(Path.join(source, "test/support/skills/s"))
    File.write!(Path.join(source, "test/support/skills/s/SKILL.md"), "---\nname: s\n---\n")
    declare(ctx.cwd, ~s|%{plugins: [{:yach_fixture, path: "#{source}"}]}|)

    mix = fn
      _dir, ["deps.get"] ->
        {:ok, ""}

      dir, ["compile"] ->
        lib = Path.join(dir, "_build/prod/lib")
        File.mkdir_p!(lib)

        for entry <- File.ls!(Path.join(artifact!(), "_build/prod/lib")),
            do:
              File.ln_s!(
                Path.join([artifact!(), "_build/prod/lib", entry]),
                Path.join(lib, entry)
              )

        {:ok, ""}
    end

    build = fn declaration, opts -> Build.run(declaration, opts ++ [mix: mix]) end
    assert {:ok, [{"yach_fixture", :ok}]} = Plugins.install(ctx.cwd, build: build)
    [%{artifact_digest: digest}] = Store.list_plugin_installs([ctx.scope])
    artifact = Path.join(Build.artifacts_dir(home()), digest)
    on_exit(fn -> File.rm_rf(artifact) end)

    assert await_status(ctx.cwd, :ready) == :ready
    assert [{"yach_fixture", dir}] = Plugins.skill_dirs(ctx.cwd)
    assert dir == Path.join(artifact, "resources/0")
    assert File.regular?(Path.join(dir, "s/SKILL.md"))
  end

  test "ready plugins contribute copied agents after home definitions", ctx do
    source = Path.join(ctx.cwd, "agent_source")
    agents = Path.join(source, "agents")
    File.mkdir_p!(agents)

    for name <- ["helper", "same"] do
      File.write!(
        Path.join(agents, "#{name}.md"),
        "---\nname: #{name}\ndescription: plugin\n---\nPrompt\n"
      )
    end

    declare(ctx.cwd, ~s|%{plugins: [{:yach_fixture, path: "#{source}"}]}|)
    assert :ok = Plugins.reload(ctx.cwd)
    assert Plugins.agent_dirs(ctx.cwd) == []

    mix = fn
      _dir, ["deps.get"] ->
        {:ok, ""}

      dir, ["compile"] ->
        lib = Path.join(dir, "_build/prod/lib")
        ebin = Path.join(lib, "yach_fixture/ebin")
        File.mkdir_p!(ebin)

        for dep <- ~w(yach_sdk splode telemetry) do
          File.ln_s!(Path.join([artifact!(), "_build/prod/lib", dep]), Path.join(lib, dep))
        end

        File.write!(Path.join(ebin, "yach_fixture.app"), """
        {application, yach_fixture,
         [{description, "agent fixture"}, {vsn, "0.0.0"}, {modules, []}, {registered, []},
          {applications, [kernel, stdlib, yach_sdk]},
          {env, [{yach_plugin, 'Elixir.Yach.SDK.AgentFixturePlugin'}]}]}.
        """)

        {:ok, ""}
    end

    build = fn declaration, opts -> Build.run(declaration, opts ++ [mix: mix]) end
    assert {:ok, [{"yach_fixture", :ok}]} = Plugins.install(ctx.cwd, build: build)
    [%{artifact_digest: digest}] = Store.list_plugin_installs([ctx.scope])
    artifact = Path.join(Build.artifacts_dir(home()), digest)
    on_exit(fn -> File.rm_rf(artifact) end)

    assert await_status(ctx.cwd, :ready) == :ready
    assert [{"yach_fixture", dir}] = Plugins.agent_dirs(ctx.cwd)
    assert File.regular?(Path.join(dir, "helper.md"))
    assert Plugins.skill_dirs(ctx.cwd) == []
    assert Plugins.agent_dirs(Path.join(ctx.cwd, "untrusted")) == []
    File.rm_rf!(source)

    agent_home = Path.join(ctx.cwd, "agent_home")
    home_dir = Path.join(agent_home, ".agents/agents")
    File.mkdir_p!(home_dir)
    File.write!(Path.join(home_dir, "same.md"), "---\nname: same\ndescription: home\n---\nHome\n")

    assert [
             %{name: "same", scope: :home_agents, plugin: nil},
             %{name: "helper", scope: :plugin, plugin: "yach_fixture", description: "plugin"},
             %{name: "general-purpose", scope: :builtin, plugin: nil}
           ] = Yach.Agents.list(ctx.cwd, home: agent_home)
  end

  test "plugins without agent folders contribute none", ctx do
    declare(ctx.cwd)
    install_row(ctx.scope)
    assert :ok = Plugins.reload(ctx.cwd)
    assert await_status(ctx.cwd, :ready) == :ready
    assert Plugins.agent_dirs(ctx.cwd) == []
  end

  test "three crashes within ten seconds end in failed, and restart recovers", ctx do
    declare(ctx.cwd)
    install_row(ctx.scope)
    :ok = Plugins.reload(ctx.cwd)

    for _ <- 1..3 do
      assert await_status(ctx.cwd, :ready) == :ready
      {:ok, %{hooks: [%{node: node} | _]}} = Plugins.snapshot(ctx.cwd)
      halt!(node)
      assert await(fn -> status(ctx.cwd) != :ready end, true) == true
    end

    assert await_status(ctx.cwd, :failed) == :failed
    assert {:error, %Unavailable{}} = Plugins.snapshot(ctx.cwd)
    assert :ok = Plugins.restart(ctx.cwd, "yach_fixture")
    assert await_status(ctx.cwd, :ready) == :ready
  end

  test "an installation made by another Yach version still boots", ctx do
    declare(ctx.cwd)
    install_row(ctx.scope, %{yach_version: "0.0.1"})
    :ok = Plugins.reload(ctx.cwd)
    assert await_status(ctx.cwd, :ready) == :ready
  end

  test "a boot that keeps failing ends in failed with the reason", ctx do
    declare(ctx.cwd)
    install_row(ctx.scope, %{manifest: Map.put(manifest!(), "skills", ["elsewhere"])})
    :ok = Plugins.reload(ctx.cwd)

    assert await_status(ctx.cwd, :failed) == :failed

    assert %{reason: "manifest changed; reinstall (3 failures in a row)"} =
             Enum.find(Plugins.list(ctx.cwd), &(&1.id == "yach_fixture"))
  end

  test "a plugin without hooks does not block the session while it is down", ctx do
    declare(ctx.cwd)
    hookless = Map.merge(manifest!(), %{"hooks" => [], "skills" => ["elsewhere"]})
    install_row(ctx.scope, %{manifest: hookless})
    :ok = Plugins.reload(ctx.cwd)

    assert await_status(ctx.cwd, :failed) == :failed
    assert {:ok, snapshot} = Plugins.snapshot(ctx.cwd)
    refute Enum.any?(snapshot.tools, &(&1.spec.name == "fixture_echo"))
  end

  test "a declared plugin that is not installed is built in the background and boots", ctx do
    test = self()

    build = fn %{id: "yach_fixture"}, _opts ->
      send(test, {:building, self()})

      receive do
        :finish -> {:ok, %{digest: Path.basename(artifact!()), manifest: manifest!()}}
      end
    end

    declare(ctx.cwd)
    :ok = Plugins.reload(ctx.cwd)
    assert :ok = Plugins.install_missing(ctx.cwd, build: build)
    assert_receive {:building, builder}

    assert status(ctx.cwd) == :installing

    assert {:error, %Unavailable{reason: "yach_fixture is installing"}} =
             Plugins.snapshot(ctx.cwd)

    # A reload or a second request while it builds starts nothing new.
    :ok = Plugins.reload(ctx.cwd)
    :ok = Plugins.install_missing(ctx.cwd, build: build)
    assert status(ctx.cwd) == :installing
    refute_receive {:building, _}, 50

    waiter = Task.async(fn -> Plugins.await_installs(ctx.cwd) end)
    assert Task.yield(waiter, 100) == nil
    send(builder, :finish)
    assert Task.await(waiter) == :ok

    assert await_status(ctx.cwd, :ready) == :ready
    assert [%{plugin_id: "yach_fixture"}] = Store.list_plugin_installs([ctx.scope])
  end

  test "a failed background build keeps its reason and is tried again on request", ctx do
    failing = fn _declaration, _opts -> {:error, {:compile, "boom"}} end
    declare(ctx.cwd)
    :ok = Plugins.reload(ctx.cwd)
    :ok = Plugins.install_missing(ctx.cwd, build: failing)

    failed = %{status: :needs_install, reason: "install failed at compile: boom"}
    entry = fn -> Map.take(hd(Plugins.list(ctx.cwd)), [:status, :reason]) end
    assert await(entry, failed) == failed
    assert Plugins.await_installs(ctx.cwd) == :ok

    :ok = Plugins.reload(ctx.cwd)
    assert entry.() == failed

    crashing = fn _declaration, _opts -> raise "builder bug" end

    ExUnit.CaptureLog.capture_log(fn ->
      :ok = Plugins.install_missing(ctx.cwd, build: crashing)
      assert await(fn -> to_string(entry.().reason) =~ "install crashed" end, true) == true
    end)

    working = fn _declaration, _opts ->
      {:ok, %{digest: Path.basename(artifact!()), manifest: manifest!()}}
    end

    :ok = Plugins.install_missing(ctx.cwd, build: working)
    assert await_status(ctx.cwd, :ready) == :ready
  end

  test "add builds first and declares the plugin only when the build works", ctx do
    entry = {:yach_fixture, path: @dep_dir}
    file = Path.join(ctx.cwd, ".yach/plugins.exs")

    failing = fn _declaration, _opts -> {:error, {:compile, "boom"}} end

    assert Plugins.add(ctx.cwd, entry, project: true, build: failing) ==
             {:error, {:compile, "boom"}}

    refute File.exists?(file)

    build = fn %{id: "yach_fixture"}, _opts ->
      {:ok, %{digest: Path.basename(artifact!()), manifest: manifest!()}}
    end

    assert Plugins.add(ctx.cwd, entry, project: true, build: build) == {:ok, file}
    assert await_status(ctx.cwd, :ready) == :ready

    assert Plugins.remove(ctx.cwd, "yach_fixture", project: true) == {:ok, file}
    assert Plugins.list(ctx.cwd) == []
    assert Store.list_plugin_installs([ctx.scope]) == []
    assert Plugins.remove(ctx.cwd, "yach_fixture", project: true) == {:error, :not_declared}

    untrusted = Path.join(ctx.cwd, "untrusted")
    File.mkdir_p!(untrusted)

    assert Plugins.add(untrusted, entry, project: true, build: build) ==
             {:error, :untrusted_project}
  end

  test "update of an undeclared plugin is an error", ctx do
    declare(ctx.cwd)
    assert Plugins.update(ctx.cwd, "typo", []) == {:error, :unknown_plugin}
  end

  test "listeners of ready plugins are routed to their node", ctx do
    declare(ctx.cwd)
    install_row(ctx.scope)
    :ok = Plugins.reload(ctx.cwd)
    assert await_status(ctx.cwd, :ready) == :ready

    {:ok, %{hooks: [%{node: node} | _]}} = Plugins.snapshot(ctx.cwd)
    listeners = Plugins.listeners(ctx.cwd)

    assert length(listeners) == 5
    assert Enum.all?(listeners, &match?(%{plugin_id: "yach_fixture", node: ^node}, &1))

    assert %{event: "turn_finished", timeout: 100} =
             Enum.find(listeners, &(&1.listener_id == "slow_listener"))

    other = Path.join(ctx.cwd, "other")
    File.mkdir_p!(other)
    assert Plugins.listeners(other) == []
  end

  test "restarting a plugin tells sessions its node is gone", ctx do
    declare(ctx.cwd)
    install_row(ctx.scope)
    :ok = Plugins.reload(ctx.cwd)
    assert await_status(ctx.cwd, :ready) == :ready

    assert :ok = Plugins.restart(ctx.cwd, "yach_fixture")
    assert_receive {:plugins, :node_down, "yach_fixture"}, 2_000
  end

  test "a stopped plugin is treated as absent until it is started again", ctx do
    declare(ctx.cwd)
    install_row(ctx.scope)
    :ok = Plugins.reload(ctx.cwd)
    assert await_status(ctx.cwd, :ready) == :ready

    assert :ok = Plugins.set_enabled(ctx.cwd, "yach_fixture", false)
    assert status(ctx.cwd) == :stopped
    assert_receive {:plugins, :node_down, "yach_fixture"}, 2_000

    assert {:ok, snapshot} = Plugins.snapshot(ctx.cwd)
    assert snapshot.hooks == []
    refute Enum.any?(snapshot.tools, &(&1.spec.name == "fixture_echo"))
    assert Plugins.skill_dirs(ctx.cwd) == []
    assert Plugins.restart(ctx.cwd, "yach_fixture") == {:error, :stopped}

    :ok = Plugins.reload(ctx.cwd)
    assert status(ctx.cwd) == :stopped

    assert :ok = Plugins.set_enabled(ctx.cwd, "yach_fixture", true)
    assert await_status(ctx.cwd, :ready) == :ready
    assert Plugins.set_enabled(ctx.cwd, "nope", false) == {:error, :unknown_plugin}
  end

  test "a plugin reads the current value of its settings on every call", ctx do
    declare(ctx.cwd)
    install_row(ctx.scope)
    :ok = Plugins.reload(ctx.cwd)
    assert await_status(ctx.cwd, :ready) == :ready

    {:ok, snapshot} = Plugins.snapshot(ctx.cwd)
    entry = Enum.find(snapshot.tools, &(&1.spec.name == "fixture_echo"))
    assert Entry.call(entry, %{"text" => "greeting"}, %{}) == {:ok, "hello"}

    Yach.SettingsHelper.put_settings([{"plugins.yach_fixture.greeting", "hi"}])
    assert Entry.call(entry, %{"text" => "greeting"}, %{}) == {:ok, "hi"}
  end

  test "details list what an installed plugin provides, even while stopped", ctx do
    declare(
      ctx.cwd,
      ~s|%{plugins: [{:yach_fixture, path: "#{@dep_dir}", disable_hooks: ["slow"]}]}|
    )

    install_row(ctx.scope)
    resources = Path.join(artifact!(), "resources")
    skill = Path.join([artifact!(), Build.resource_path(0), "s"])
    File.mkdir_p!(skill)
    File.write!(Path.join(skill, "SKILL.md"), "---\nname: s\ndescription: d\n---\n")
    on_exit(fn -> File.rm_rf!(resources) end)

    :ok = Plugins.reload(ctx.cwd)
    :ok = Plugins.set_enabled(ctx.cwd, "yach_fixture", false)

    assert {:ok, details} = Plugins.details(ctx.cwd, "yach_fixture")
    assert details.status == :stopped
    assert [%{"name" => "fixture_echo"}] = details.manifest["tools"]
    assert details.disable_hooks == ["slow"]
    assert [%{name: "s", plugin: "yach_fixture"}] = details.skills
    assert details.agents == []
    assert [%{key: "plugins.yach_fixture.greeting", value: "hello"}] = details.settings
    assert Plugins.details(ctx.cwd, "nope") == {:error, :unknown_plugin}
  end

  test "a stopped plugin that is not installed does not block the session", ctx do
    declare(ctx.cwd)
    :ok = Plugins.reload(ctx.cwd)
    assert {:error, %Unavailable{}} = Plugins.snapshot(ctx.cwd)

    assert :ok = Plugins.set_enabled(ctx.cwd, "yach_fixture", false)
    assert {:ok, %{hooks: []}} = Plugins.snapshot(ctx.cwd)

    assert :ok = Plugins.set_enabled(ctx.cwd, "yach_fixture", true)
    assert status(ctx.cwd) == :needs_install
  end

  test "declarations keep file order and only installed ones restart", ctx do
    declare(
      ctx.cwd,
      ~s|%{plugins: [{:zzz_first, path: "/nope"}, {:yach_fixture, path: "#{@dep_dir}"}]}|
    )

    install_row(ctx.scope)
    :ok = Plugins.reload(ctx.cwd)
    assert Enum.map(Plugins.list(ctx.cwd), & &1.id) == ["zzz_first", "yach_fixture"]
    assert await_status(ctx.cwd, :ready) == :ready
    assert Plugins.restart(ctx.cwd, "zzz_first") == {:error, :needs_install}
    assert Plugins.restart(ctx.cwd, "nope") == {:error, :unknown_plugin}

    assert {:error, %Unavailable{reason: "zzz_first needs install"}} =
             Plugins.snapshot(ctx.cwd)
  end

  test "missing rows, untrusted config, overrides and name collisions", ctx do
    declare(ctx.cwd)
    :ok = Plugins.reload(ctx.cwd)
    assert status(ctx.cwd) == :needs_install

    assert {:error, %Unavailable{reason: "yach_fixture needs install"}} =
             Plugins.snapshot(ctx.cwd)

    untrusted = Path.join(ctx.cwd, "untrusted")
    File.mkdir_p!(Path.join(untrusted, ".yach"))
    File.write!(Path.join(untrusted, ".yach/plugins.exs"), "raise \"never evaluated\"")
    assert :ok = Plugins.reload(untrusted)
    assert Plugins.list(untrusted) == []
    assert {:ok, %{hooks: []}} = Plugins.snapshot(untrusted)

    taken = %Yach.Tool.Entry{
      spec: %{name: "fixture_echo", description: "d", parameters: %{}},
      dispatch: {Kernel, :+, []}
    }

    :ok = Yach.Tool.Registry.register(taken)
    install_row(ctx.scope)
    :ok = Plugins.reload(ctx.cwd)
    assert await_status(ctx.cwd, :failed) == :failed
    assert %{reason: reason} = Enum.find(Plugins.list(ctx.cwd), &(&1.id == "yach_fixture"))
    assert reason =~ "fixture_echo"
  end

  test "install builds through the seam, update keeps the old node on failure, reload swaps",
       ctx do
    declare(ctx.cwd)
    :ok = Plugins.reload(ctx.cwd)

    build = fn _declaration, _opts ->
      {:ok, %{digest: Path.basename(artifact!()), manifest: manifest!()}}
    end

    assert {:ok, [{"yach_fixture", :ok}]} = Plugins.install(ctx.cwd, build: build)
    assert await_status(ctx.cwd, :ready) == :ready
    {:ok, %{hooks: [%{node: node} | _]}} = Plugins.snapshot(ctx.cwd)
    pid = os_pid(node)

    failing = fn _declaration, _opts -> {:error, {:compile, "boom"}} end

    assert {:ok, [{"yach_fixture", {:error, {:compile, "boom"}}}]} =
             Plugins.update(ctx.cwd, "yach_fixture", build: failing)

    assert status(ctx.cwd) == :ready
    assert os_pid(node) == pid

    install_row(ctx.scope, %{artifact_digest: "other"})
    File.ln_s!(artifact!(), Path.join(Build.artifacts_dir(home()), "other"))
    on_exit(fn -> File.rm(Path.join(Build.artifacts_dir(home()), "other")) end)
    :ok = Plugins.reload(ctx.cwd)
    assert await_status(ctx.cwd, :ready) == :ready
    {:ok, %{hooks: [%{node: new_node} | _]}} = Plugins.snapshot(ctx.cwd)
    assert new_node != node
    assert os_pid(new_node) != pid
  end

  describe "MCP entries" do
    setup %{tmp_dir: tmp} do
      home = Path.join(tmp, "mcp_home")
      Yach.MCPCase.start_catalog!(home)

      Yach.MCPCase.write_mcp_exs(
        home,
        ~s|fake: [transport: {:stdio, command: "x", env: %{"X" => {:env, "YACH_MCP_NEVER_SET"}}}, direct_tools: ["echo"]]|
      )

      :ok
    end

    test "snapshots and entries include the proxy and direct tools", ctx do
      :ok = Plugins.reload(ctx.cwd)
      digest = get_in(:sys.get_state(Catalog).scopes, ["global", :declarations, "fake", :digest])
      Catalog.put_catalog("global", "fake", [%{"name" => "echo"}], %{}, digest)
      :sys.get_state(Yach.MCP.Catalog)

      names = Enum.map(Plugins.entries(ctx.cwd).tools, & &1.spec.name)
      assert "mcp" in names and "fake__echo" in names
    end

    test "a plugin tool may not take the name of a direct MCP tool", ctx do
      :ok = Plugins.reload(ctx.cwd)
      digest = get_in(:sys.get_state(Catalog).scopes, ["global", :declarations, "fake", :digest])
      Catalog.put_catalog("global", "fake", [%{"name" => "echo"}], %{}, digest)
      :sys.get_state(Yach.MCP.Catalog)

      [tool] = manifest!()["tools"]
      declare(ctx.cwd)

      install_row(ctx.scope, %{
        manifest: %{manifest!() | "tools" => [%{tool | "name" => "fake__echo"}]}
      })

      :ok = Plugins.reload(ctx.cwd)

      # Refused before any node boots, so the status is already final.
      assert %{status: :failed, reason: "tool names already taken: fake__echo"} =
               Enum.find(Plugins.list(ctx.cwd), &(&1.id == "yach_fixture"))
    end

    test "a plugin tool may not take the a2a names, with or without agents", ctx do
      [tool] = manifest!()["tools"]
      declare(ctx.cwd)

      install_row(ctx.scope, %{
        manifest: %{
          manifest!()
          | "tools" => [%{tool | "name" => "a2a"}, %{tool | "name" => "a2a__research"}]
        }
      })

      :ok = Plugins.reload(ctx.cwd)

      assert %{status: :failed, reason: "tool names already taken: a2a, a2a__research"} =
               Enum.find(Plugins.list(ctx.cwd), &(&1.id == "yach_fixture"))
    end
  end
end
