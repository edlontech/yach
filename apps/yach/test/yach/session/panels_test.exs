defmodule Yach.Session.PanelsTest do
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Sessions
  alias Yach.Store
  alias Yach.Team

  @moduletag :tmp_dir

  @definition %{
    "action" => "define",
    "name" => "test-board",
    "title" => "Test board",
    "instruction" => "Keep the latest test outcome here.",
    "fields" => [
      %{"name" => "suite", "type" => "status"},
      %{"name" => "failures", "type" => "number"}
    ],
    "scope" => "global"
  }

  setup %{tmp_dir: cwd} do
    Mimic.set_mimic_global()
    File.mkdir_p!(Path.join(cwd, ".yach/agents"))
    File.write!(Path.join(cwd, ".yach/plugins.exs"), "%{plugins: []}")
    :ok = Yach.ProjectTrust.grant(cwd)

    File.write!(
      Path.join(cwd, ".yach/agents/engineer.md"),
      "---\nname: engineer\ndescription: Builds things\n---\nYou are an engineer.\n"
    )

    :ok
  end

  defp start_root(cwd) do
    {:ok, id} = Sessions.start(model: "fake:m", cwd: cwd)
    on_exit(fn -> Sessions.stop(id) end)
    Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)
    id
  end

  defp server(id), do: Yach.Session.Registry.whereis({:server, id})
  defp panel(id, args, by \\ "root"), do: GenServer.call(server(id), {:panel, args, by})

  defp set_call(values),
    do: %Sycophant.ToolCall{
      id: "set-#{System.unique_integer([:positive])}",
      name: "panel",
      arguments: %{"action" => "set", "name" => "test-board", "values" => values}
    }

  # A user prompt or task starting with "set" answers with a panel set tool
  # call; everything else answers "ok".
  defp stub_model do
    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      case List.last(messages) do
        %{role: :user, content: "set " <> status} ->
          response(model, messages, nil, [set_call(%{"suite" => status})])

        _other ->
          response(model, messages, "ok")
      end
    end)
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

  test "define, activate and set from a turn update the widget and persist", %{tmp_dir: cwd} do
    stub_model()
    id = start_root(cwd)

    assert {:ok, "defined test-board (global)"} = panel(id, @definition)

    assert {:ok, ~s(test-board "Test board": suite=-, failures=-)} =
             panel(id, %{"action" => "activate", "name" => "test-board"})

    assert_receive %Yach.Event{
      type: :ui_widget,
      data: %{source: "core", key: "panel:test-board", lines: [%{title: "Test board"}]}
    }

    assert :ok = Session.prompt(id, "set ok")
    assert_receive %Yach.Event{type: :tool_call_finished, data: %{result: {:ok, text}}}, 1_000
    assert text == ~s(test-board "Test board": suite=ok, failures=-)
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000

    assert_receive %Yach.Event{
      type: :ui_widget,
      data: %{
        key: "panel:test-board",
        lines: [%{fields: [%{value: "ok"} | _], updated_by: "root"}]
      }
    }

    assert [%{name: "test-board", position: 1, values: %{"suite" => "ok"}, updated_by: "root"}] =
             Store.list_session_panels(id)

    assert [%{"name" => "test-board", "values" => %{"suite" => "ok"}}] = Session.panels(id)
  end

  defp ci_plugin(status) do
    field = [%{"name" => "state", "type" => "status"}]

    panels = [
      %{"name" => "build", "title" => "Build", "writers" => "plugin", "fields" => field},
      %{"name" => "notes", "title" => "Notes", "writers" => "model", "fields" => field}
    ]

    Mimic.stub(Yach.Plugins, :list, fn _cwd ->
      [%{id: "ci", status: status, manifest: %{"panels" => panels}}]
    end)
  end

  test "a plugin panel takes writes from its declared writers and hides while the plugin is down",
       %{tmp_dir: cwd} do
    ci_plugin(:ready)
    id = start_root(cwd)
    plugin = fn name, values -> GenServer.call(server(id), {:ui, :panel, "ci", name, values}) end

    assert {:ok, _} = plugin.("build", %{"state" => "ok"})

    assert_receive %Yach.Event{
      type: :ui_widget,
      data: %{key: "panel:ci/build", lines: [%{fields: [%{value: "ok"}], updated_by: "ci"}]}
    }

    assert {:error, "panel ci/build is written by its plugin only"} =
             panel(id, %{"action" => "set", "name" => "ci/build", "values" => %{}})

    assert {:ok, _} = plugin.("notes", %{})

    assert {:error, "panel ci/notes is written by the model only"} =
             plugin.("notes", %{"state" => "ok"})

    assert {:ok, _} = plugin.("notes", nil)
    assert {:ok, _} = plugin.("notes", nil)

    ci_plugin(:stopped)
    send(server(id), {:plugins, :changed})
    assert_receive %Yach.Event{type: :ui_widget, data: %{key: "panel:ci/build", lines: nil}}
    assert Session.panels(id) == []

    ci_plugin(:ready)
    send(server(id), {:plugins, :changed})

    assert_receive %Yach.Event{
      type: :ui_widget,
      data: %{key: "panel:ci/build", lines: [%{fields: [%{value: "ok"}]}]}
    }

    assert [%{"name" => "ci/build"}] = Session.panels(id)

    # The plugin writes again before the session hears it is back.
    ci_plugin(:stopped)
    send(server(id), {:plugins, :changed})
    ci_plugin(:ready)
    assert {:ok, _} = plugin.("build", %{"state" => "fail"})
    send(server(id), {:plugins, :changed})
    assert [%{"values" => %{"state" => "fail"}}] = Session.panels(id)
  end

  test "a killed root server restores its panels and widgets", %{tmp_dir: cwd} do
    stub_model()
    id = start_root(cwd)
    {:ok, _} = panel(id, @definition)
    {:ok, _} = panel(id, %{"action" => "activate", "name" => "test-board"})

    {:ok, _} =
      panel(id, %{"action" => "set", "name" => "test-board", "values" => %{"failures" => 3}})

    Process.exit(server(id), :kill)
    assert_receive %Yach.Event{type: :session_started}, 1_000

    assert %{{"core", "panel:test-board"} => [%{fields: [_, %{value: 3}]}]} = Session.widgets(id)
    assert [%{"values" => %{"failures" => 3}}] = Session.panels(id)
  end

  test "a teammate's set reaches the root widget", %{tmp_dir: cwd} do
    stub_model()
    root = start_root(cwd)
    {:ok, _} = panel(root, @definition)
    {:ok, _} = panel(root, %{"action" => "activate", "name" => "test-board"})

    assert {:ok, "engineer-1"} = Team.spawn(root, "engineer", "set warn")

    assert_receive %Yach.Event{
                     session_id: ^root,
                     type: :ui_widget,
                     data: %{
                       key: "panel:test-board",
                       lines: [%{fields: [%{value: "warn"} | _], updated_by: "engineer-1"}]
                     }
                   },
                   2_000

    assert [%{"updated_by" => "engineer-1"}] = Session.panels(root)
  end

  test "parallel sets from two callers keep both fields", %{tmp_dir: cwd} do
    stub_model()
    id = start_root(cwd)
    {:ok, _} = panel(id, @definition)
    {:ok, _} = panel(id, %{"action" => "activate", "name" => "test-board"})
    assert_receive %Yach.Event{type: :ui_widget}

    [a, b] =
      Task.await_many([
        Task.async(fn ->
          panel(
            id,
            %{"action" => "set", "name" => "test-board", "values" => %{"suite" => "fail"}},
            "x"
          )
        end),
        Task.async(fn ->
          panel(
            id,
            %{"action" => "set", "name" => "test-board", "values" => %{"failures" => 2}},
            "y"
          )
        end)
      ])

    assert {:ok, _} = a
    assert {:ok, _} = b
    assert_receive %Yach.Event{type: :ui_widget, data: %{key: "panel:test-board"}}
    assert_receive %Yach.Event{type: :ui_widget, data: %{key: "panel:test-board"}}
    assert [%{"values" => %{"suite" => "fail", "failures" => 2}}] = Session.panels(id)
  end

  test "set with no values or a non-object values is handled", %{tmp_dir: cwd} do
    stub_model()
    id = start_root(cwd)
    {:ok, _} = panel(id, @definition)
    {:ok, _} = panel(id, %{"action" => "activate", "name" => "test-board"})

    assert {:ok, ~s(test-board "Test board": suite=-, failures=-)} =
             panel(id, %{"action" => "set", "name" => "test-board"})

    assert {:error, "values must be an object"} =
             panel(id, %{"action" => "set", "name" => "test-board", "values" => "x"})
  end

  test "activate twice is idempotent, deactivate clears the widget, unknown names error", %{
    tmp_dir: cwd
  } do
    stub_model()
    id = start_root(cwd)
    {:ok, _} = panel(id, @definition)

    assert {:error, ~s(no structure "nope"; define it or check /panels)} =
             panel(id, %{"action" => "activate", "name" => "nope"})

    assert {:error, ~s(panel "test-board" is not active; activate it first)} =
             panel(id, %{"action" => "set", "name" => "test-board", "values" => %{}})

    assert {:error, ~s(panel "test-board" is not active)} =
             panel(id, %{"action" => "deactivate", "name" => "test-board"})

    {:ok, _} = panel(id, %{"action" => "activate", "name" => "test-board"})

    {:ok, _} =
      panel(id, %{"action" => "set", "name" => "test-board", "values" => %{"suite" => "ok"}})

    assert {:ok, text} = panel(id, %{"action" => "activate", "name" => "test-board"})
    assert text =~ "suite=ok"
    assert [_] = Session.panels(id)

    assert {:ok, list} = panel(id, %{"action" => "list"})

    assert list ==
             ~s|test-board "Test board": suite=ok, failures=-\navailable: test-board (global)|

    assert {:ok, "deactivated test-board"} =
             panel(id, %{"action" => "deactivate", "name" => "test-board"})

    assert_receive %Yach.Event{type: :ui_widget, data: %{key: "panel:test-board", lines: nil}}
    assert Session.panels(id) == []
    assert Store.list_session_panels(id) == []

    assert {:ok, "no active panels\navailable: test-board (global)"} =
             panel(id, %{"action" => "list"})

    assert {:error, "unknown action"} = panel(id, %{"action" => "dance"})
    assert {:error, "missing name"} = panel(id, %{"action" => "set"})
  end

  test "deactivating renumbers the stored positions so restore keeps the strip order",
       %{tmp_dir: cwd} do
    stub_model()
    id = start_root(cwd)
    {:ok, _} = panel(id, @definition)
    {:ok, _} = panel(id, %{@definition | "name" => "second"})
    {:ok, _} = panel(id, %{@definition | "name" => "third"})
    {:ok, _} = panel(id, %{"action" => "activate", "name" => "test-board"})
    {:ok, _} = panel(id, %{"action" => "activate", "name" => "second"})
    {:ok, _} = panel(id, %{"action" => "deactivate", "name" => "test-board"})
    {:ok, _} = panel(id, %{"action" => "activate", "name" => "third"})

    assert [%{name: "second", position: 1}, %{name: "third", position: 2}] =
             Store.list_session_panels(id)
  end

  test "define of an active name keeps the active snapshot and says so", %{tmp_dir: cwd} do
    stub_model()
    id = start_root(cwd)
    {:ok, _} = panel(id, @definition)
    {:ok, _} = panel(id, %{"action" => "activate", "name" => "test-board"})

    assert {:ok,
            "defined test-board (project); active panels keep their current shape until re-activated"} =
             panel(id, %{@definition | "title" => "New board", "scope" => "project"})

    assert [%{"structure" => %{"title" => "Test board"}}] = Session.panels(id)
  end

  test "facade activate_panel and deactivate_panel work with by operator", %{tmp_dir: cwd} do
    stub_model()
    id = start_root(cwd)
    {:ok, _} = panel(id, @definition)

    assert {:ok, _} = Session.activate_panel(id, "test-board")
    assert_receive %Yach.Event{type: :ui_widget, data: %{key: "panel:test-board", lines: [_]}}
    assert {:error, _} = Session.activate_panel(id, "nope")
    assert {:ok, "deactivated test-board"} = Session.deactivate_panel(id, "test-board")
    assert Session.panels(id) == []
  end

  test "the system prompt names active panels without values and stays identical across set calls",
       %{tmp_dir: cwd} do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      send(owner, {:system, hd(messages).content})
      response(model, messages, "ok")
    end)

    id = start_root(cwd)
    {:ok, _} = panel(id, @definition)
    {:ok, _} = panel(id, %{"action" => "activate", "name" => "test-board"})

    :ok = Session.prompt(id, "one")
    assert_receive {:system, first}, 1_000
    assert_receive %Yach.Event{type: :turn_finished}, 1_000

    {:ok, _} =
      panel(id, %{"action" => "set", "name" => "test-board", "values" => %{"failures" => 4242}})

    :ok = Session.prompt(id, "two")
    assert_receive {:system, second}, 1_000
    assert_receive %Yach.Event{type: :turn_finished}, 1_000

    assert first == second
    assert first =~ ~s(- test-board "Test board": Keep the latest test outcome here.)
    assert first =~ "fields: suite (status), failures (number)"
    refute first =~ "4242"
  end

  test "a teammate session refuses panel actions", %{tmp_dir: cwd} do
    stub_model()
    root = start_root(cwd)
    assert {:ok, "engineer-1"} = Team.spawn(root, "engineer", "idle")
    assert_receive %Yach.Event{type: :turn_started, session_id: ^root}, 2_000
    {:ok, child} = Team.finished_session(root, "engineer-1")

    assert {:error, "panels unavailable: root session not running"} =
             panel(child, %{"action" => "list"})

    assert {:error, "panels unavailable: root session not running"} =
             Session.activate_panel(child, "x")

    assert Session.panels(child) == []
  end
end
