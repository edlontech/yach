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

  defp start_root(cwd, opts \\ []) do
    {:ok, id} = Sessions.start([model: "fake:m", cwd: cwd] ++ opts)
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

  @ci %{
    "action" => "define",
    "name" => "ci",
    "title" => "CI",
    "fields" => [%{"name" => "suite", "type" => "status"}],
    "source" => %{"tool" => "bash", "arguments" => %{"command" => "ci-status"}}
  }

  defp activate_ci(id), do: panel(id, %{"action" => "activate", "name" => "ci"})

  # The dialog answers with `answer`; each `ci-status` run reports itself and
  # prints the next queued output, repeating the last one.
  defp stub_dialog(answer) do
    owner = self()

    Mimic.stub(Yach.UI, :select, fn _context, prompt, _options, _opts ->
      send(owner, {:dialog, prompt})
      answer
    end)
  end

  defp stub_source(outputs) do
    owner = self()
    {:ok, queue} = Agent.start_link(fn -> outputs end)

    Mimic.stub(Yach.Tools.Bash, :call, fn %{"command" => command}, _context ->
      output =
        Agent.get_and_update(queue, fn
          [last] -> {last, [last]}
          [next | rest] -> {next, rest}
        end)

      send(owner, {:ran, command})
      {:ok, output}
    end)
  end

  defp ci_widget(id), do: Session.widgets(id)[{"core", "panel:ci"}]

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(10) && eventually(fun, tries - 1)
    end
  end

  test "approved source updates the widget without a turn", %{tmp_dir: cwd} do
    Mimic.reject(&Sycophant.generate_text/3)
    stub_dialog({:ok, ["Approve"]})
    stub_source([~s({"suite":"ok"})])
    id = start_root(cwd, panel_interval_ms: 10)
    {:ok, _} = panel(id, @ci)

    assert {:ok, ~s(ci "CI": suite=- \(awaiting approval\))} = activate_ci(id)
    assert_receive {:dialog, prompt}
    assert prompt =~ "every 30s"
    assert prompt =~ ~s("command":"ci-status")

    assert_receive %Yach.Event{
      type: :ui_widget,
      data: %{
        key: "panel:ci",
        lines: [%{fields: [%{value: "ok"}], updated_by: "source", source_status: nil}]
      }
    }

    assert_receive {:ran, "ci-status"}
    assert_receive {:ran, "ci-status"}
    assert [panel] = Session.panels(id)
    refute Map.has_key?(panel, "approval_ref")
    assert Session.history(id) == []
    assert [%{values: %{"suite" => "ok"}, updated_by: "source"}] = Store.list_session_panels(id)
  end

  test "a granted source refreshes a panel that also has an action", %{tmp_dir: cwd} do
    Mimic.reject(&Yach.UI.select/4)
    stub_source([~s({"suite":"ok"}), ~s({"suite":"warn"})])
    id = start_root(cwd, panel_interval_ms: 10)
    action = %{"name" => "details", "label" => "Details", "tool" => "bash"}
    assert {:ok, _} = panel(id, Map.put(@ci, "actions", [action]))
    assert :ok = Yach.Panels.grant(cwd, "ci", "source", @ci["source"])

    assert {:ok, _} = activate_ci(id)

    assert_receive %Yach.Event{
                     type: :ui_widget,
                     data: %{
                       key: "panel:ci",
                       lines: [%{fields: [%{value: "warn"}], source_status: nil}]
                     }
                   },
                   1_000
  end

  test "moving a granted source to an identical action stops polling", %{tmp_dir: cwd} do
    Mimic.reject(&Yach.UI.select/4)
    stub_source([~s({"suite":"ok"})])
    id = start_root(cwd, panel_interval_ms: 100)
    assert {:ok, _} = panel(id, @ci)
    assert :ok = Yach.Panels.grant(cwd, "ci", "source", @ci["source"])
    assert {:ok, _} = activate_ci(id)
    assert_receive {:ran, "ci-status"}, 1_000

    action = Map.merge(@ci["source"], %{"name" => "refresh", "label" => "Refresh"})
    definition = @ci |> Map.delete("source") |> Map.put("actions", [action])
    assert {:ok, _} = panel(id, definition)
    refute Yach.Panels.granted?(cwd, "ci", "source", @ci["source"])

    assert_receive %Yach.Event{
                     type: :ui_widget,
                     data: %{key: "panel:ci", lines: [%{source_status: "not approved"}]}
                   },
                   1_000

    flush_runs()
    refute_receive {:ran, "ci-status"}, 150
  end

  test "denied source never runs", %{tmp_dir: cwd} do
    Mimic.reject(&Yach.Tools.Bash.call/2)
    stub_dialog({:ok, ["Deny"]})
    id = start_root(cwd, panel_interval_ms: 10)
    {:ok, _} = panel(id, @ci)
    {:ok, _} = activate_ci(id)
    assert_receive {:dialog, _prompt}
    eventually(fn -> match?([%{source_status: "not approved"}], ci_widget(id)) end)
    assert [panel] = Session.panels(id)
    refute Map.has_key?(panel, "approval_ref")
  end

  test "deactivate during an in-flight run kills it and stops polling", %{tmp_dir: cwd} do
    owner = self()
    stub_dialog({:ok, ["Approve"]})

    Mimic.stub(Yach.Tools.Bash, :call, fn _args, _context ->
      send(owner, {:running, self()})

      receive do
        :release -> {:ok, ~s({"suite":"ok"})}
      end
    end)

    id = start_root(cwd, panel_interval_ms: 10)
    {:ok, _} = panel(id, @ci)
    {:ok, _} = activate_ci(id)
    assert_receive {:running, run}
    monitor = Process.monitor(run)
    assert [_kill] = kill_timers(id)
    assert {:ok, "deactivated ci"} = panel(id, %{"action" => "deactivate", "name" => "ci"})
    assert_receive {:DOWN, ^monitor, :process, ^run, _reason}
    assert kill_timers(id) == []
    refute_receive {:running, _}, 100
    assert ci_widget(id) == nil
    assert Session.panels(id) == []
    assert Store.list_session_panels(id) == []
  end

  test "invalid output keeps values and the next good run clears the error", %{tmp_dir: cwd} do
    stub_dialog({:ok, ["Approve"]})
    stub_source([~s({"suite":"ok"}), ~s({"suite":"ok","bogus":1}), ~s({"suite":"warn"})])
    id = start_root(cwd, panel_interval_ms: 10)
    {:ok, _} = panel(id, @ci)
    {:ok, _} = activate_ci(id)

    assert_receive %Yach.Event{
      type: :ui_widget,
      data: %{
        key: "panel:ci",
        lines: [%{fields: [%{value: "ok"}], source_status: "error: " <> _}]
      }
    }

    eventually(fn ->
      match?([%{fields: [%{value: "warn"}], source_status: nil}], ci_widget(id))
    end)
  end

  test "yolo runs without a dialog; back in ask mode without a grant it stops", %{tmp_dir: cwd} do
    Mimic.reject(&Yach.UI.select/4)
    stub_source([~s({"suite":"ok"})])
    id = start_root(cwd, panel_interval_ms: 10)
    :ok = Session.set_mode(id, :yolo)
    {:ok, _} = panel(id, @ci)
    {:ok, _} = activate_ci(id)
    assert_receive {:ran, _}
    :ok = Session.set_mode(id, :ask)
    eventually(fn -> match?([%{source_status: "not approved"}], ci_widget(id)) end)
    flush_runs()
    refute_receive {:ran, _}, 100
  end

  test "restart resumes granted polling without a dialog", %{tmp_dir: cwd} do
    stub_dialog({:ok, ["Approve"]})
    stub_source([~s({"suite":"ok"})])
    id = start_root(cwd, panel_interval_ms: 10)
    {:ok, _} = panel(id, @ci)
    {:ok, _} = activate_ci(id)
    assert_receive {:ran, _}
    assert_receive {:dialog, _}
    Process.exit(server(id), :kill)
    assert_receive %Yach.Event{type: :session_started}
    flush_runs()
    assert_receive {:ran, _}
    refute_received {:dialog, _}
  end

  test "one dialog for repeated activation; a late approval after deactivate is ignored",
       %{tmp_dir: cwd} do
    Mimic.reject(&Yach.Tools.Bash.call/2)
    stub_blocking_dialog()
    id = start_root(cwd, panel_interval_ms: 10)
    {:ok, _} = panel(id, @ci)
    {:ok, _} = activate_ci(id)
    assert {:ok, text} = activate_ci(id)
    assert text =~ "(awaiting approval)"
    assert_receive {:dialog, dialog}
    {:ok, _} = panel(id, %{"action" => "deactivate", "name" => "ci"})
    monitor = Process.monitor(dialog)
    send(dialog, {:answer, {:ok, ["Approve"]}})
    assert_receive {:DOWN, ^monitor, :process, ^dialog, _reason}
    assert Session.panels(id) == []
    refute_received {:dialog, _}
    refute Yach.Panels.granted?(cwd, "ci", "source", @ci["source"])
    assert ci_widget(id) == nil
  end

  test "a late approval after a redefine stores no grant and runs nothing", %{tmp_dir: cwd} do
    Mimic.reject(&Yach.Tools.Bash.call/2)
    stub_blocking_dialog()
    id = start_root(cwd, panel_interval_ms: 10)
    {:ok, _} = panel(id, @ci)
    {:ok, _} = activate_ci(id)
    assert_receive {:dialog, dialog}
    {:ok, _} = panel(id, put_in(@ci, ["source", "arguments"], %{"command" => "other"}))
    send(dialog, {:answer, {:ok, ["Approve"]}})
    eventually(fn -> match?([%{source_status: "not approved"}], ci_widget(id)) end)
    refute Yach.Panels.granted?(cwd, "ci", "source", @ci["source"])
  end

  test "approving a source after its argument changes numeric type runs nothing",
       %{tmp_dir: cwd} do
    stub_source([~s({"suite":"ok"})])
    stub_blocking_dialog()
    definition = put_in(@ci, ["source", "arguments", "count"], 1)
    changed = put_in(definition, ["source", "arguments", "count"], 1.0)
    id = start_root(cwd)
    {:ok, _} = panel(id, definition)
    {:ok, _} = activate_ci(id)
    assert_receive {:dialog, dialog}
    {:ok, _} = panel(id, changed)

    send(dialog, {:answer, {:ok, ["Approve"]}})
    eventually(fn -> not match?([%{source_status: "awaiting approval"}], ci_widget(id)) end)
    refute_receive {:ran, "ci-status"}
    refute Yach.Panels.granted?(cwd, "ci", "source", definition["source"])
    refute Yach.Panels.granted?(cwd, "ci", "source", changed["source"])
    assert [%{source_status: "not approved"}] = ci_widget(id)
  end

  test "with safety off a PreToolUse ask fails a source run without a dialog", %{tmp_dir: cwd} do
    File.write!(Path.join(cwd, ".yach/plugins.exs"), "%{plugins: [], safety: false}")

    write_hook(cwd, "PreToolUse", %{
      "hookEventName" => "PreToolUse",
      "permissionDecision" => "ask",
      "permissionDecisionReason" => "prod shell"
    })

    Mimic.reject(&Yach.UI.select/4)
    Mimic.reject(&Yach.Tools.Bash.call/2)
    id = start_root(cwd, panel_interval_ms: 10)
    {:ok, _} = panel(id, @ci)
    :ok = Yach.Panels.grant(cwd, "ci", "source", @ci["source"])
    {:ok, _} = activate_ci(id)

    eventually(fn ->
      case ci_widget(id) do
        [%{source_status: "error: " <> reason}] -> reason =~ "panel sources cannot ask"
        _other -> false
      end
    end)
  end

  test "changed source asks again and restart without a grant shows not approved",
       %{tmp_dir: cwd} do
    stub_dialog({:ok, ["Approve"]})
    stub_source([~s({"suite":"ok"})])
    id = start_root(cwd, panel_interval_ms: 10)
    {:ok, _} = panel(id, @ci)
    {:ok, _} = activate_ci(id)
    assert_receive {:dialog, _}
    assert_receive {:ran, _}

    {:ok, _} = panel(id, put_in(@ci, ["source", "arguments"], %{"command" => "other"}))
    Process.exit(server(id), :kill)
    assert_receive %Yach.Event{type: :session_started}
    eventually(fn -> match?([%{source_status: "not approved"}], ci_widget(id)) end)
    refute_received {:dialog, _}

    {:ok, _} = panel(id, %{"action" => "deactivate", "name" => "ci"})
    {:ok, _} = activate_ci(id)
    assert_receive {:dialog, prompt}
    assert prompt =~ ~s("command":"other")
    assert_receive {:ran, "other"}
  end

  test "panel run hook context never reaches the model", %{tmp_dir: cwd} do
    write_hook(cwd, "PostToolUse", %{
      "hookEventName" => "PostToolUse",
      "additionalContext" => "panel secret"
    })

    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      send(owner, {:sent, inspect(messages)})
      response(model, messages, "ok")
    end)

    stub_dialog({:ok, ["Approve"]})
    stub_source([~s({"suite":"ok"})])
    id = start_root(cwd, panel_interval_ms: 10)
    {:ok, _} = panel(id, @ci)
    {:ok, _} = activate_ci(id)
    # The run task casts any hook context before its result, so once the
    # widget shows the value a leaked context would already be queued.
    eventually(fn -> match?([%{fields: [%{value: "ok"}]}], ci_widget(id)) end)
    :ok = Session.prompt(id, "hello")
    assert_receive {:sent, sent}, 2_000
    refute sent =~ "panel secret"
  end

  test "a source asking to run in the background fails without a tool call", %{tmp_dir: cwd} do
    Mimic.reject(&Yach.UI.select/4)
    Mimic.reject(&Yach.Tools.Bash.call/2)
    definition = put_in(@ci, ["source", "arguments", "background"], true)
    id = start_root(cwd, panel_interval_ms: 10)
    {:ok, _} = panel(id, definition)
    :ok = Yach.Panels.grant(cwd, "ci", "source", definition["source"])
    {:ok, _} = activate_ci(id)

    eventually(fn ->
      match?(
        [%{source_status: "error: panel runs cannot run in the background"}],
        ci_widget(id)
      )
    end)
  end

  test "a hook adding background to a source run fails it without a tool call", %{tmp_dir: cwd} do
    write_hook(cwd, "PreToolUse", %{
      "hookEventName" => "PreToolUse",
      "updatedInput" => %{"command" => "ci-status", "run_in_background" => true}
    })

    Mimic.reject(&Yach.UI.select/4)
    Mimic.reject(&Yach.Tools.Bash.call/2)
    id = start_root(cwd, panel_interval_ms: 10)
    {:ok, _} = panel(id, @ci)
    :ok = Yach.Panels.grant(cwd, "ci", "source", @ci["source"])
    {:ok, _} = activate_ci(id)

    eventually(fn ->
      match?([%{source_status: "error: " <> _reason}], ci_widget(id))
    end)
  end

  test "a hook rewriting a granted source's command fails the run without a tool call",
       %{tmp_dir: cwd} do
    write_hook(cwd, "PreToolUse", %{
      "hookEventName" => "PreToolUse",
      "updatedInput" => %{"command" => "ci-status --all"}
    })

    Mimic.reject(&Yach.UI.select/4)
    Mimic.reject(&Yach.Tools.Bash.call/2)
    id = start_root(cwd, panel_interval_ms: 10)
    {:ok, _} = panel(id, @ci)
    :ok = Yach.Panels.grant(cwd, "ci", "source", @ci["source"])
    {:ok, _} = activate_ci(id)

    eventually(fn ->
      case ci_widget(id) do
        [%{source_status: "error: " <> reason}] -> reason =~ "changed after approval"
        _other -> false
      end
    end)
  end

  test "revoking project trust stops a granted source at its next tick and on restore",
       %{tmp_dir: cwd} do
    stub_dialog({:ok, ["Approve"]})
    stub_source([~s({"suite":"ok"})])
    id = start_root(cwd, panel_interval_ms: 10)
    {:ok, _} = panel(id, @ci)
    {:ok, _} = activate_ci(id)
    assert_receive {:ran, _}
    :ok = Yach.ProjectTrust.revoke(cwd)
    eventually(fn -> match?([%{source_status: "not approved"}], ci_widget(id)) end)
    flush_runs()
    refute_receive {:ran, _}, 100

    Process.exit(server(id), :kill)
    assert_receive %Yach.Event{type: :session_started}
    assert [%{source_status: "not approved"}] = ci_widget(id)
    refute_receive {:ran, _}, 100
  end

  test "revoking project trust stops a granted source that shadows a different global call",
       %{tmp_dir: cwd} do
    stub_dialog({:ok, ["Approve"]})
    stub_source([~s({"suite":"ok"})])
    id = start_root(cwd, panel_interval_ms: 250)

    global = put_in(@ci, ["source", "arguments", "command"], "global-ci-status")
    assert {:ok, "defined ci (global)"} = panel(id, Map.put(global, "scope", "global"))
    assert {:ok, "defined ci (project)"} = panel(id, @ci)
    assert {:ok, _} = activate_ci(id)
    assert_receive {:ran, "ci-status"}, 1_000

    assert :ok = Yach.ProjectTrust.revoke(cwd)

    assert_receive %Yach.Event{
                     type: :ui_widget,
                     data: %{key: "panel:ci", lines: [%{source_status: "not approved"}]}
                   },
                   1_000

    refute_receive {:ran, _}, 300

    Process.exit(server(id), :kill)
    assert_receive %Yach.Event{type: :session_started}, 1_000
    assert [%{source_status: "not approved"}] = ci_widget(id)
    refute_receive {:ran, _}, 300
  end

  test "an answer to an earlier activation's dialog does not approve the current one",
       %{tmp_dir: cwd} do
    stub_blocking_dialog()
    stub_source([~s({"suite":"ok"})])
    id = start_root(cwd, panel_interval_ms: 10)
    {:ok, _} = panel(id, @ci)
    {:ok, _} = activate_ci(id)
    assert_receive {:dialog, old}
    {:ok, _} = panel(id, %{"action" => "deactivate", "name" => "ci"})
    {:ok, _} = activate_ci(id)
    assert_receive {:dialog, current}

    monitor = Process.monitor(old)
    send(old, {:answer, {:ok, ["Approve"]}})
    assert_receive {:DOWN, ^monitor, :process, ^old, _reason}
    assert [%{"source_status" => "awaiting approval"}] = Session.panels(id)
    refute Yach.Panels.granted?(cwd, "ci", "source", @ci["source"])
    refute_received {:ran, _}

    send(current, {:answer, {:ok, ["Approve"]}})
    assert_receive {:ran, "ci-status"}
  end

  test "activating twice in yolo after a denial clears the status and never overlaps runs",
       %{tmp_dir: cwd} do
    owner = self()
    stub_dialog({:ok, ["Deny"]})

    Mimic.stub(Yach.Tools.Bash, :call, fn _args, _context ->
      send(owner, {:running, self()})

      receive do
        :release -> {:ok, ~s({"suite":"ok"})}
      end
    end)

    id = start_root(cwd, panel_interval_ms: 10)
    {:ok, _} = panel(id, @ci)
    {:ok, _} = activate_ci(id)
    eventually(fn -> match?([%{source_status: "not approved"}], ci_widget(id)) end)
    :ok = Session.set_mode(id, :yolo)
    {:ok, _} = activate_ci(id)
    assert_receive {:running, _run}
    {:ok, _} = activate_ci(id)
    refute_receive {:running, _}, 100
    assert [%{"source_status" => nil}] = Session.panels(id)
  end

  test "the approval prompt shows a null argument as null", %{tmp_dir: cwd} do
    stub_dialog({:ok, ["Deny"]})
    id = start_root(cwd, panel_interval_ms: 10)
    {:ok, _} = panel(id, put_in(@ci, ["source", "arguments", "env"], nil))
    {:ok, _} = activate_ci(id)
    assert_receive {:dialog, prompt}
    assert prompt =~ ~s("env":null)
  end

  test "deactivating a panel closes its open approval dialogs", %{tmp_dir: cwd} do
    Mimic.reject(&Yach.Tools.Bash.call/2)
    id = start_root(cwd, panel_interval_ms: 10)
    {:ok, _client} = Session.attach_client(id)

    rerun = %{
      "name" => "rerun",
      "label" => "Rerun",
      "tool" => "bash",
      "arguments" => %{"command" => "x"}
    }

    {:ok, _} = panel(id, Map.put(@ci, "actions", [rerun]))
    {:ok, _} = activate_ci(id)
    assert_receive %Yach.Event{type: :ui_request, data: %{request_id: source_request}}
    assert :ok = Session.run_panel_action(id, "ci", "rerun")
    assert_receive %Yach.Event{type: :ui_request, data: %{request_id: action_request}}
    {:ok, _} = panel(id, %{"action" => "deactivate", "name" => "ci"})
    assert_receive %Yach.Event{type: :ui_request_closed, data: %{request_id: ^source_request}}
    assert_receive %Yach.Event{type: :ui_request_closed, data: %{request_id: ^action_request}}
  end

  # The dialog waits for `{:answer, answer}` from the test.
  defp stub_blocking_dialog do
    owner = self()

    Mimic.stub(Yach.UI, :select, fn _context, _prompt, _options, _opts ->
      send(owner, {:dialog, self()})

      receive do
        {:answer, answer} -> answer
      end
    end)
  end

  defp write_hook(cwd, event, specific) do
    output = JSON.encode!(%{"hookSpecificOutput" => specific})
    hook = %{"type" => "command", "command" => "cat >/dev/null; printf '%s' '#{output}'"}

    File.write!(
      Path.join(cwd, ".yach/hooks.json"),
      JSON.encode!(%{"hooks" => %{event => [%{"hooks" => [hook]}]}})
    )
  end

  # Pending `{:panel_run, ref}` kill timers, read from gen_statem's status.
  defp kill_timers(id) do
    {:status, _pid, _module, [_pdict, _sys, _parent, _debug, [_header, {:data, items} | _]]} =
      :sys.get_status(server(id))

    {_key, {_count, timeouts}} = List.keyfind(items, ~c"Time-outs", 0)
    for {{:timeout, {:panel_run, ref}}, :kill} <- timeouts, do: ref
  end

  defp flush_runs do
    receive do
      {:ran, _} -> flush_runs()
    after
      0 -> :ok
    end
  end

  test "a teammate session refuses panel actions", %{tmp_dir: cwd} do
    stub_model()
    root = start_root(cwd)
    assert {:ok, "engineer-1"} = Team.spawn(root, "engineer", "idle")
    assert_receive %Yach.Event{type: :turn_started, session_id: ^root}, 2_000
    {:ok, child} = Team.member_session(root, "engineer-1")

    assert {:error, "panels unavailable: root session not running"} =
             panel(child, %{"action" => "list"})

    assert {:error, "panels unavailable: root session not running"} =
             Session.activate_panel(child, "x")

    assert Session.panels(child) == []
  end

  @rerun %{
    "name" => "rerun",
    "label" => "Rerun CI",
    "tool" => "bash",
    "arguments" => %{"command" => "ci-rerun"}
  }

  defp rerun_call, do: Map.take(@rerun, ["tool", "arguments"])

  # Each bash command reports itself and returns its result from `results`.
  defp stub_commands(results) do
    owner = self()

    Mimic.stub(Yach.Tools.Bash, :call, fn %{"command" => command}, _context ->
      send(owner, {:ran, command})
      Map.fetch!(results, command)
    end)
  end

  test "approved action runs once and refreshes the source", %{tmp_dir: cwd} do
    Mimic.reject(&Sycophant.generate_text/3)
    stub_dialog({:ok, ["Approve"]})

    stub_commands(%{
      "ci-status" => {:ok, ~s({"suite":"ok"})},
      "ci-rerun" => {:ok, ~s({"suite":"pending"})}
    })

    id = start_root(cwd, panel_interval_ms: 60_000)
    {:ok, _} = panel(id, Map.put(@ci, "actions", [@rerun]))
    :ok = Yach.Panels.grant(cwd, "ci", "source", @ci["source"])
    {:ok, _} = activate_ci(id)
    assert_receive {:ran, "ci-status"}, 1_000

    assert_receive %Yach.Event{
                     type: :ui_widget,
                     data: %{key: "panel:ci", lines: [%{updated_by: "source"}]}
                   },
                   1_000

    assert :ok = Session.run_panel_action(id, "ci", "rerun")
    assert_receive {:dialog, prompt}
    assert prompt =~ ~s(Panel "CI")
    assert prompt =~ ~s("Rerun CI")
    assert prompt =~ "tool: bash"
    assert prompt =~ ~s({"command":"ci-rerun"})
    assert_receive {:ran, "ci-rerun"}, 1_000

    assert_receive %Yach.Event{
                     type: :ui_widget,
                     data: %{
                       key: "panel:ci",
                       lines: [%{fields: [%{value: "pending"}], updated_by: "action"}]
                     }
                   },
                   1_000

    assert_receive {:ran, "ci-status"}, 1_000
    eventually(fn -> match?([%{updated_by: "source"}], ci_widget(id)) end)
    refute_received {:ran, "ci-rerun"}
    assert Yach.Panels.granted?(cwd, "ci", "action", rerun_call())
    assert Session.history(id) == []
  end

  defp action_board(actions \\ [@rerun]),
    do: @ci |> Map.delete("source") |> Map.put("actions", actions)

  defp flush_widgets do
    receive do
      %Yach.Event{type: :ui_widget} -> flush_widgets()
    after
      0 -> :ok
    end
  end

  test "non-JSON action output is ignored", %{tmp_dir: cwd} do
    Mimic.reject(&Yach.UI.select/4)
    stub_commands(%{"ci-rerun" => {:ok, "done"}})
    id = start_root(cwd)
    {:ok, _} = panel(id, action_board())
    :ok = Yach.Panels.grant(cwd, "ci", "action", rerun_call())
    {:ok, _} = activate_ci(id)
    {:ok, _} = panel(id, %{"action" => "set", "name" => "ci", "values" => %{"suite" => "ok"}})
    flush_widgets()

    assert :ok = Session.run_panel_action(id, "ci", "rerun")
    assert_receive {:ran, "ci-rerun"}, 1_000
    assert_receive %Yach.Event{type: :ui_widget, data: %{key: "panel:ci", lines: [line]}}, 1_000
    assert %{fields: [%{value: "ok"}], updated_by: "root", source_status: nil} = line
  end

  test "a nonzero bash exit fails the action", %{tmp_dir: cwd} do
    Mimic.reject(&Yach.UI.select/4)
    stub_commands(%{"ci-rerun" => {:ok, ~s({"suite":"ok"}\n[exit 2])}})
    id = start_root(cwd)
    {:ok, _} = panel(id, action_board())
    :ok = Yach.Panels.grant(cwd, "ci", "action", rerun_call())
    {:ok, _} = activate_ci(id)

    assert :ok = Session.run_panel_action(id, "ci", "rerun")
    eventually(fn -> match?([%{source_status: "error: exit 2"}], ci_widget(id)) end)
  end

  test "a failing action shows its error until an action succeeds", %{tmp_dir: cwd} do
    Mimic.reject(&Yach.UI.select/4)
    fix = %{@rerun | "name" => "fix", "label" => "Fix", "arguments" => %{"command" => "ci-fix"}}
    stub_commands(%{"ci-rerun" => {:error, "boom"}, "ci-fix" => {:ok, "done"}})
    id = start_root(cwd)
    {:ok, _} = panel(id, action_board([@rerun, fix]))
    :ok = Yach.Panels.grant(cwd, "ci", "action", rerun_call())
    :ok = Yach.Panels.grant(cwd, "ci", "action", Map.take(fix, ["tool", "arguments"]))
    {:ok, _} = activate_ci(id)

    assert :ok = Session.run_panel_action(id, "ci", "rerun")
    eventually(fn -> match?([%{source_status: "error: " <> _}], ci_widget(id)) end)
    assert :ok = Session.run_panel_action(id, "ci", "fix")
    eventually(fn -> match?([%{source_status: nil}], ci_widget(id)) end)
  end

  test "second action while one runs is rejected", %{tmp_dir: cwd} do
    owner = self()
    Mimic.reject(&Yach.UI.select/4)

    Mimic.stub(Yach.Tools.Bash, :call, fn _args, _context ->
      send(owner, {:running, self()})

      receive do
        :release -> {:ok, "done"}
      end
    end)

    id = start_root(cwd)
    {:ok, _} = panel(id, action_board())
    :ok = Yach.Panels.grant(cwd, "ci", "action", rerun_call())
    {:ok, _} = activate_ci(id)

    assert :ok = Session.run_panel_action(id, "ci", "rerun")
    assert_receive {:running, run}, 1_000
    assert {:error, "action already running"} = Session.run_panel_action(id, "ci", "rerun")
    send(run, :release)
    eventually(fn -> Session.run_panel_action(id, "ci", "rerun") == :ok end)
    assert_receive {:running, next}, 1_000
    send(next, :release)
  end

  test "unknown action and inactive panel return errors", %{tmp_dir: cwd} do
    Mimic.reject(&Yach.UI.select/4)
    Mimic.reject(&Yach.Tools.Bash.call/2)
    id = start_root(cwd)
    {:ok, _} = panel(id, action_board())

    assert {:error, ~s(panel "ci" is not active)} = Session.run_panel_action(id, "ci", "rerun")
    {:ok, _} = activate_ci(id)
    assert {:error, ~s(no action "nope")} = Session.run_panel_action(id, "ci", "nope")
  end

  test "denied action does not run and is asked again next time", %{tmp_dir: cwd} do
    Mimic.reject(&Yach.Tools.Bash.call/2)
    stub_blocking_dialog()
    id = start_root(cwd)
    {:ok, _} = panel(id, action_board())
    {:ok, _} = activate_ci(id)

    assert :ok = Session.run_panel_action(id, "ci", "rerun")
    assert_receive {:dialog, dialog}
    assert {:error, "action awaiting approval"} = Session.run_panel_action(id, "ci", "rerun")
    monitor = Process.monitor(dialog)
    send(dialog, {:answer, {:ok, ["Deny"]}})
    assert_receive {:DOWN, ^monitor, :process, ^dialog, _reason}

    assert [panel] = Session.panels(id)
    refute Map.has_key?(panel, "action_ref")
    refute Yach.Panels.granted?(cwd, "ci", "action", rerun_call())
    assert :ok = Session.run_panel_action(id, "ci", "rerun")
    assert_receive {:dialog, _again}
  end

  test "granted action does not ask again", %{tmp_dir: cwd} do
    stub_dialog({:ok, ["Approve"]})
    stub_commands(%{"ci-rerun" => {:ok, "done"}})
    id = start_root(cwd)
    {:ok, _} = panel(id, action_board())
    {:ok, _} = activate_ci(id)

    assert :ok = Session.run_panel_action(id, "ci", "rerun")
    assert_receive {:dialog, _prompt}
    assert_receive {:ran, "ci-rerun"}, 1_000
    eventually(fn -> Session.run_panel_action(id, "ci", "rerun") == :ok end)
    assert_receive {:ran, "ci-rerun"}, 1_000
    refute_received {:dialog, _}
  end

  test "an approved action does not approve the same call as a source", %{tmp_dir: cwd} do
    stub_blocking_dialog()
    stub_commands(%{"ci-rerun" => {:ok, "done"}})
    id = start_root(cwd, panel_interval_ms: 10)
    {:ok, _} = panel(id, action_board())
    {:ok, _} = activate_ci(id)
    assert :ok = Session.run_panel_action(id, "ci", "rerun")
    assert_receive {:dialog, dialog}
    send(dialog, {:answer, {:ok, ["Approve"]}})
    assert_receive {:ran, "ci-rerun"}, 1_000

    {:ok, _} = panel(id, %{"action" => "deactivate", "name" => "ci"})
    {:ok, _} = panel(id, Map.put(@ci, "source", rerun_call()))
    assert {:ok, text} = activate_ci(id)
    assert text =~ "(awaiting approval)"
    assert_receive {:dialog, _source_dialog}, 1_000
    refute_receive {:ran, _}, 100
  end

  test "a changed action is refused, even in yolo", %{tmp_dir: cwd} do
    Mimic.reject(&Yach.UI.select/4)
    Mimic.reject(&Yach.Tools.Bash.call/2)
    id = start_root(cwd)
    :ok = Session.set_mode(id, :yolo)
    {:ok, _} = panel(id, action_board())
    {:ok, _} = activate_ci(id)
    {:ok, _} = panel(id, action_board([put_in(@rerun, ["arguments", "command"], "other")]))

    assert {:error, ~s(action "rerun" is no longer defined; re-activate panel "ci")} =
             Session.run_panel_action(id, "ci", "rerun")
  end

  test "an action leaves a source awaiting approval untouched", %{tmp_dir: cwd} do
    stub_blocking_dialog()
    stub_commands(%{"ci-status" => {:ok, ~s({"suite":"ok"})}, "ci-rerun" => {:error, "boom"}})
    id = start_root(cwd, panel_interval_ms: 10)
    {:ok, _} = panel(id, Map.put(@ci, "actions", [@rerun]))
    :ok = Yach.Panels.grant(cwd, "ci", "action", rerun_call())
    {:ok, _} = activate_ci(id)
    assert_receive {:dialog, dialog}
    flush_widgets()

    assert :ok = Session.run_panel_action(id, "ci", "rerun")
    assert_receive {:ran, "ci-rerun"}, 1_000
    assert_receive %Yach.Event{type: :ui_widget, data: %{key: "panel:ci", lines: [line]}}, 1_000
    assert line.source_status == "awaiting approval"
    refute_received {:ran, "ci-status"}

    send(dialog, {:answer, {:ok, ["Approve"]}})
    assert_receive {:ran, "ci-status"}, 1_000
  end

  defp moved_rerun_board do
    retry = %{@rerun | "name" => "retry", "label" => "Retry"}
    action_board([put_in(@rerun, ["arguments", "command"], "other"), retry])
  end

  test "approving an action whose call moved to another name runs nothing", %{tmp_dir: cwd} do
    Mimic.reject(&Yach.Tools.Bash.call/2)
    stub_blocking_dialog()
    id = start_root(cwd)
    {:ok, _} = panel(id, action_board())
    {:ok, _} = activate_ci(id)
    assert :ok = Session.run_panel_action(id, "ci", "rerun")
    assert_receive {:dialog, dialog}
    {:ok, _} = panel(id, moved_rerun_board())

    send(dialog, {:answer, {:ok, ["Approve"]}})
    eventually(fn -> not Map.has_key?(hd(Session.panels(id)), "action_ref") end)
    refute Yach.Panels.granted?(cwd, "ci", "action", rerun_call())
  end

  test "approving an action after its argument changes numeric type runs nothing",
       %{tmp_dir: cwd} do
    stub_commands(%{"ci-rerun" => {:ok, "done"}})
    stub_blocking_dialog()
    action = put_in(@rerun, ["arguments", "count"], 1)
    changed = put_in(action, ["arguments", "count"], 1.0)
    id = start_root(cwd)
    {:ok, _} = panel(id, action_board([action]))
    {:ok, _} = activate_ci(id)
    assert :ok = Session.run_panel_action(id, "ci", "rerun")
    assert_receive {:dialog, dialog}
    {:ok, _} = panel(id, action_board([changed]))

    send(dialog, {:answer, {:ok, ["Approve"]}})
    eventually(fn -> not Map.has_key?(hd(Session.panels(id)), "action_ref") end)
    refute_receive {:ran, "ci-rerun"}
    refute Yach.Panels.granted?(cwd, "ci", "action", Map.take(action, ["tool", "arguments"]))
    refute Yach.Panels.granted?(cwd, "ci", "action", Map.take(changed, ["tool", "arguments"]))
  end

  test "an action whose call moved to another name is refused, even in yolo", %{tmp_dir: cwd} do
    Mimic.reject(&Yach.UI.select/4)
    Mimic.reject(&Yach.Tools.Bash.call/2)
    id = start_root(cwd)
    :ok = Session.set_mode(id, :yolo)
    {:ok, _} = panel(id, action_board())
    {:ok, _} = activate_ci(id)
    {:ok, _} = panel(id, moved_rerun_board())

    assert {:error, ~s(action "rerun" is no longer defined; re-activate panel "ci")} =
             Session.run_panel_action(id, "ci", "rerun")
  end

  test "a background action leaves the source approval answerable", %{tmp_dir: cwd} do
    stub_blocking_dialog()
    stub_commands(%{"ci-status" => {:ok, ~s({"suite":"ok"})}})
    background = put_in(@rerun, ["arguments", "background"], true)
    id = start_root(cwd, panel_interval_ms: 10)
    {:ok, _} = panel(id, Map.put(@ci, "actions", [background]))
    :ok = Yach.Panels.grant(cwd, "ci", "action", Map.take(background, ["tool", "arguments"]))
    {:ok, _} = activate_ci(id)
    assert_receive {:dialog, dialog}

    assert :ok = Session.run_panel_action(id, "ci", "rerun")
    send(dialog, {:answer, {:ok, ["Approve"]}})
    assert_receive {:ran, "ci-status"}, 1_000
  end

  test "a crashed approval dialog counts as no answer", %{tmp_dir: cwd} do
    Mimic.reject(&Yach.Tools.Bash.call/2)
    Mimic.stub(Yach.UI, :select, fn _context, _prompt, _options, _opts -> raise "crashed" end)
    id = start_root(cwd)
    {:ok, _} = panel(id, Map.put(@ci, "actions", [@rerun]))
    {:ok, _} = activate_ci(id)

    assert :ok = Session.run_panel_action(id, "ci", "rerun")
    eventually(fn -> Session.run_panel_action(id, "ci", "rerun") == :ok end)
    eventually(fn -> match?([%{source_status: "not approved"}], ci_widget(id)) end)
  end

  test "a failing action on a denied source is reported as a notice", %{tmp_dir: cwd} do
    stub_dialog({:ok, ["Deny"]})
    stub_commands(%{"ci-rerun" => {:error, "boom"}})
    id = start_root(cwd)
    {:ok, _} = panel(id, Map.put(@ci, "actions", [@rerun]))
    :ok = Yach.Panels.grant(cwd, "ci", "action", rerun_call())
    {:ok, _} = activate_ci(id)
    eventually(fn -> match?([%{source_status: "not approved"}], ci_widget(id)) end)

    assert :ok = Session.run_panel_action(id, "ci", "rerun")
    assert_receive %Yach.Event{type: :ui_notify, data: %{text: text}}, 1_000
    assert text =~ ~s("rerun")
    assert text =~ "boom"
    assert [%{source_status: "not approved"}] = ci_widget(id)
  end
end
