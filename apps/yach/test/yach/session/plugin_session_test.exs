defmodule Yach.Session.PluginSessionTest do
  @moduledoc """
  A session in a project whose fixture plugin runs on a real peer: plugin
  commands dispatch, plugin UI is tagged with the plugin id and cleared when
  its node dies, a project declaration hides the global one, and a restarted
  catalog reloads for live sessions.
  """
  use Yach.DataCase, async: false
  import Yach.PluginCase

  alias Yach.Plugins
  alias Yach.ProjectTrust
  alias Yach.Session
  alias Yach.Sessions
  alias Yach.Store

  @moduletag :tmp_dir
  @dep_dir "/nonexistent/fixture"
  @declaration ~s|%{plugins: [{:yach_fixture, path: "#{@dep_dir}"}]}|

  setup %{tmp_dir: cwd} do
    :ok = ProjectTrust.grant(cwd)
    File.mkdir_p!(Path.join(cwd, ".yach"))
    File.write!(Path.join(cwd, ".yach/plugins.exs"), @declaration)
    install_row(ProjectTrust.scope_key(cwd))

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.checkout(Yach.Repo)
      Plugins.reload(cwd)
    end)

    %{cwd: cwd}
  end

  test "a plugin command runs and its widget is cleared when its node dies", %{cwd: cwd} do
    handler = attach_telemetry([[:yach, :plugin, :stop], [:yach, :plugin, :status]])
    id = start_session(cwd)
    assert await(fn -> ready?(cwd) end, true) == true

    assert :ok = Session.command(id, "fixture_cmd", "widget")

    assert_receive %Yach.Event{
                     type: :ui_widget,
                     data: %{source: "yach_fixture", key: "fixture", lines: ["fixture widget"]}
                   },
                   2_000

    assert_receive %Yach.Event{type: :command_finished, data: %{result: :ok}}, 2_000
    assert_received {^handler, [:yach, :plugin, :stop], %{event: :call}}
    assert_received {^handler, [:yach, :plugin, :status], %{plugin_id: "yach_fixture"}}

    {:ok, %{hooks: [%{node: node} | _]}} = Plugins.snapshot(cwd)
    halt(node)

    assert_receive %Yach.Event{
                     type: :ui_widget,
                     data: %{source: "yach_fixture", key: "fixture", lines: nil}
                   },
                   2_000
  end

  test "restarting a plugin clears its widget", %{cwd: cwd} do
    id = start_session(cwd)
    assert await(fn -> ready?(cwd) end, true) == true
    assert :ok = Session.command(id, "fixture_cmd", "widget")
    assert_receive %Yach.Event{type: :ui_widget, data: %{lines: ["fixture widget"]}}, 2_000

    assert :ok = Plugins.restart(cwd, "yach_fixture")

    assert_receive %Yach.Event{
                     type: :ui_widget,
                     data: %{source: "yach_fixture", key: "fixture", lines: nil}
                   },
                   2_000
  end

  test "a project declaration hides the global one's tools and commands", %{cwd: cwd} do
    global = Path.join([home(), ".yach", "plugins.exs"])
    original = File.read!(global)
    File.write!(global, String.replace(@declaration, "]}", "], safety: false}"))
    install_row("global")
    on_exit(fn -> File.write!(global, original) end)

    other = Path.join(cwd, "other")
    File.mkdir_p!(other)
    :ok = Plugins.reload(other)
    :ok = Plugins.reload(cwd)
    assert await(fn -> ready?(cwd) and ready?(other) end, true) == true

    {:ok, project} = Plugins.snapshot(cwd)
    {:ok, outside} = Plugins.snapshot(other)
    assert Enum.count(project.tools, &(&1.spec.name == "fixture_echo")) == 1
    assert Enum.count(project.commands, &(&1.name == "fixture_cmd")) == 1
    assert Enum.count(outside.tools, &(&1.spec.name == "fixture_echo")) == 1
    assert [%{node: project_node} | _] = project.hooks
    assert [%{node: global_node} | _] = outside.hooks
    assert project_node != global_node
    assert %{dispatch: {_, _, [^project_node | _]}} = fixture_echo(project)
    assert Enum.count(Plugins.entries(cwd).tools, &(&1.spec.name == "fixture_echo")) == 1
  end

  test "a restarted catalog reloads for live sessions", %{cwd: cwd} do
    id = start_session(cwd)
    assert await(fn -> ready?(cwd) end, true) == true

    catalog = Process.whereis(Plugins)
    Process.exit(catalog, :kill)
    assert await(fn -> Process.whereis(Plugins) not in [nil, catalog] end, true) == true
    assert await(fn -> ready?(cwd) end, true) == true
    assert Session.status(id) == :idle
  end

  defp ready?(cwd), do: match?([%{status: :ready} | _], Plugins.list(cwd))

  defp fixture_echo(snapshot), do: Enum.find(snapshot.tools, &(&1.spec.name == "fixture_echo"))

  defp halt(node) do
    :erpc.call(node, :erlang, :halt, [])
  catch
    :error, {:erpc, :noconnection} -> :ok
  end

  defp install_row(scope) do
    {:ok, _} =
      Store.upsert_plugin_install(%{
        scope_key: scope,
        plugin_id: "yach_fixture",
        source: %{"dep" => inspect({:yach_fixture, path: @dep_dir})},
        artifact_digest: Path.basename(artifact!()),
        manifest: manifest!(),
        yach_version: Application.spec(:yach, :vsn) |> to_string()
      })
  end

  defp attach_telemetry(events) do
    test = self()
    handler = make_ref()

    :telemetry.attach_many(
      inspect(handler),
      events,
      fn event, _measurements, metadata, _ -> send(test, {handler, event, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(inspect(handler)) end)
    handler
  end

  defp start_session(cwd) do
    {:ok, id} = Sessions.start(model: "fake:m", cwd: cwd)
    on_exit(fn -> Sessions.stop(id) end)
    Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)
    id
  end
end
