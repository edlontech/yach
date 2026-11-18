defmodule Yach.Session.PluginSessionTest do
  @moduledoc """
  A session in a project whose fixture plugin runs on a real peer: plugin
  commands dispatch, plugin panels are named after the plugin and hidden
  while its node is down, a project declaration hides the global one, and a restarted
  catalog reloads for live sessions.
  """
  use Yach.DataCase, async: false
  import Yach.PluginCase
  import ExUnit.CaptureLog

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

    # Runs before the sandbox rolls back, so untrust the project to drop its
    # plugins (and their settings) from the global catalog.
    on_exit(fn ->
      ProjectTrust.revoke(cwd)
      Plugins.reload(cwd)
    end)

    %{cwd: cwd}
  end

  test "a plugin command shows its panel, hidden when its node dies", %{cwd: cwd} do
    handler = attach_telemetry([[:yach, :plugin, :stop], [:yach, :plugin, :status]])
    id = start_session(cwd)
    assert await(fn -> ready?(cwd) end, true) == true

    assert :ok = Session.command(id, "fixture_cmd", "panel")

    assert_receive %Yach.Event{
                     type: :ui_widget,
                     data: %{
                       key: "panel:yach_fixture/board",
                       lines: [%{title: "Fixture board", fields: [%{value: "ok"}]}]
                     }
                   },
                   2_000

    assert_receive %Yach.Event{type: :command_finished, data: %{result: :ok}}, 2_000
    assert_received {^handler, [:yach, :plugin, :stop], %{event: :call}}
    assert_received {^handler, [:yach, :plugin, :status], %{plugin_id: "yach_fixture"}}

    {:ok, %{hooks: [%{node: node} | _]}} = Plugins.snapshot(cwd)
    halt(node)

    assert_receive %Yach.Event{
                     type: :ui_widget,
                     data: %{key: "panel:yach_fixture/board", lines: nil}
                   },
                   2_000

    :ok = Sessions.stop(id)
  end

  test "restarting a plugin hides its panel, then shows it again with its values",
       %{cwd: cwd} do
    id = start_session(cwd)
    assert await(fn -> ready?(cwd) end, true) == true
    assert :ok = Session.command(id, "fixture_cmd", "panel")
    assert_receive %Yach.Event{type: :ui_widget, data: %{key: "panel:yach_fixture/board"}}, 2_000

    assert :ok = Plugins.restart(cwd, "yach_fixture")

    assert_receive %Yach.Event{
                     type: :ui_widget,
                     data: %{key: "panel:yach_fixture/board", lines: nil}
                   },
                   2_000

    assert_receive %Yach.Event{
                     type: :ui_widget,
                     data: %{
                       key: "panel:yach_fixture/board",
                       lines: [%{fields: [%{value: "ok"}]}]
                     }
                   },
                   5_000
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

  test "a picture a plugin tool returns reaches the model after the tool results", %{cwd: cwd} do
    File.write!(
      Path.join(cwd, ".yach/plugins.exs"),
      ~s|%{plugins: [{:yach_fixture, path: "#{@dep_dir}", disable_hooks: ["slow", "policy"]}], safety: false}|
    )

    :ok = Plugins.reload(cwd)
    Mimic.set_mimic_global()
    call = %Sycophant.ToolCall{id: "c1", name: "fixture_echo", arguments: %{"text" => "image"}}

    Mimic.expect(Sycophant, :generate_text, 2, fn model, messages, _opts ->
      if Enum.any?(messages, &(&1.role == :tool_result)),
        do: response(model, messages, "done"),
        else: response(model, messages, nil, [call])
    end)

    id = start_session(cwd)
    assert await(fn -> ready?(cwd) end, true) == true
    assert :ok = Session.prompt(id, "shot")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 5_000

    assert [_prompt, _call, %{role: :tool_result, content: "shot"}, held, _done] =
             Enum.map(Session.history(id), & &1.message)

    assert %{
             role: :user,
             content: [
               %Sycophant.Message.Content.Text{text: "[image from fixture_echo]"},
               %Sycophant.Message.Content.Image{media_type: "image/png", data: "iVBORw0KGgo="}
             ],
             metadata: %{"tool_images" => %{"tool_call_id" => "c1"}}
           } = held
  end

  describe "listeners" do
    setup do
      Process.register(self(), :yach_listener_probe)
      :ok
    end

    test "session_started reaches a ready plugin once and again after a restart", %{cwd: cwd} do
      id = start_session(cwd)

      assert_receive {:yach_listener, "session_started", %{"recovered" => false}, "yach_fixture"},
                     5_000

      assert_receive %Yach.Event{
                       type: :ui_segment,
                       data: %{
                         source: "yach_fixture",
                         key: "fixture",
                         segment: %{text: "fixture segment"}
                       }
                     },
                     2_000

      assert %{{"yach_fixture", "fixture"} => _} = Session.segments(id)
      refute_receive {:yach_listener, "session_started", _, _}, 300

      assert :ok = Plugins.restart(cwd, "yach_fixture")

      assert_receive %Yach.Event{
                       type: :ui_segment,
                       data: %{source: "yach_fixture", key: "fixture", segment: nil}
                     },
                     2_000

      assert_receive {:yach_listener, "session_started", _, "yach_fixture"}, 5_000

      assert_receive %Yach.Event{
                       type: :ui_segment,
                       data: %{source: "yach_fixture", segment: %{text: "fixture segment"}}
                     },
                     2_000
    end

    test "model_changed reaches listeners", %{cwd: cwd} do
      id = start_session(cwd)
      assert_receive {:yach_listener, "session_started", _, _}, 5_000
      assert :ok = Session.set_model(id, "fake:other")

      assert_receive {:yach_listener, "model_changed", %{"model" => "fake:other"},
                      "yach_fixture"},
                     2_000
    end

    test "a turn notifies its tool call and its end without waiting on a slow listener",
         %{cwd: cwd} do
      File.write!(
        Path.join(cwd, ".yach/plugins.exs"),
        ~s|%{plugins: [{:yach_fixture, path: "#{@dep_dir}", disable_hooks: ["slow"]}], safety: false}|
      )

      :ok = Plugins.reload(cwd)
      Mimic.set_mimic_global()
      call = %Sycophant.ToolCall{id: "c1", name: "fixture_echo", arguments: %{"text" => "hi"}}

      Mimic.expect(Sycophant, :generate_text, 2, fn model, messages, _opts ->
        if List.last(messages).role == :user,
          do: response(model, messages, nil, [call]),
          else: response(model, messages, "done")
      end)

      id = start_session(cwd)
      assert_receive {:yach_listener, "session_started", _, _}, 5_000

      log =
        capture_log(fn ->
          assert :ok = Session.prompt(id, "echo")

          assert_receive {:yach_listener, "tool_call_finished",
                          %{"tool" => "fixture_echo", "call_id" => "c1", "ok" => true},
                          "yach_fixture"},
                         5_000

          assert_receive {:yach_listener, "turn_finished",
                          %{
                            "outcome" => "completed",
                            "turn_id" => turn_id,
                            "model" => "fake:m",
                            "usage" => %{"input_tokens" => 1},
                            "context_tokens" => tokens
                          }, "yach_fixture"},
                         5_000

          assert is_binary(turn_id) and is_integer(tokens)
          Process.sleep(300)
        end)

      assert log =~ "listener yach_fixture/slow_listener failed on turn_finished"

      assert turn_events() == [
               :turn_started,
               :tool_call_started,
               :tool_call_finished,
               :turn_finished
             ]
    end
  end

  defp turn_events do
    receive do
      %Yach.Event{type: type}
      when type in [:turn_started, :tool_call_started, :tool_call_finished, :turn_finished] ->
        [type | turn_events()]

      %Yach.Event{} ->
        turn_events()
    after
      0 -> []
    end
  end

  defp response(model, messages, text, calls \\ []) do
    assistant = %Sycophant.Message{role: :assistant, content: text, tool_calls: calls}

    {:ok,
     %Sycophant.Response{
       model: model,
       text: text,
       tool_calls: calls,
       finish_reason: if(calls == [], do: :stop, else: :tool_use),
       usage: %Sycophant.Usage{input_tokens: 1, output_tokens: 1},
       context: %Sycophant.Context{messages: messages ++ [assistant]}
     }}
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
