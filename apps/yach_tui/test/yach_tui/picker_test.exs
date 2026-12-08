defmodule YachTui.PickerTest do
  use ExUnit.Case, async: true

  alias ExRatatui.Style
  alias ExRatatui.Text
  alias ExRatatui.Text.Line
  alias ExRatatui.Text.Span
  alias YachTui.Picker

  defp labels(picker), do: Enum.map(picker.items, &Picker.plain(elem(&1, 0)))

  test "session labels end with the first prompt on one line, cut to 120 characters" do
    base = %{model: "openai:m", updated_at: ~U[2026-10-06 18:05:00Z]}

    sessions = [
      Map.merge(base, %{id: "aaaaaaaa11", first_prompt: "fix the\n  flaky\ttest "}),
      Map.merge(base, %{id: "bbbbbbbb22", first_prompt: String.duplicate("x", 200)}),
      Map.merge(base, %{id: "cccccccc33", first_prompt: nil})
    ]

    assert labels(Picker.sessions(sessions, :project_sessions)) == [
             "aaaaaaaa  openai:m  2026-10-06 18:05  fix the flaky test",
             "bbbbbbbb  openai:m  2026-10-06 18:05  " <> String.duplicate("x", 120),
             "cccccccc  openai:m  2026-10-06 18:05"
           ]

    assert sessions |> Picker.sessions() |> Picker.filter("flaky") |> labels() ==
             ["aaaaaaaa  openai:m  2026-10-06 18:05  fix the flaky test"]
  end

  test "sessions are labelled by short id, model and update time in input order" do
    sessions = [
      %{
        id: "abcdef1234",
        root_session_id: "r",
        model: "openai:m",
        updated_at: ~U[2026-10-06 18:05:00Z]
      },
      %{
        id: "0123456789",
        root_session_id: "r",
        model: "anthropic:h",
        updated_at: ~U[2026-10-05 09:00:00Z]
      }
    ]

    picker = Picker.sessions(sessions)
    assert picker.kind == :sessions
    assert picker.selected == 0

    assert picker.items == [
             {"abcdef12  openai:m  2026-10-06 18:05", "abcdef1234"},
             {"01234567  anthropic:h  2026-10-05 09:00", "0123456789"}
           ]
  end

  test "panels lists active panels, then a header and structures with scope tags; empty shows the hint" do
    structure = %{
      "name" => "test-board",
      "title" => "Test board",
      "instruction" => "",
      "fields" => []
    }

    active = %{
      "name" => "test-board",
      "structure" => structure,
      "values" => %{},
      "updated_by" => "reviewer"
    }

    other = %{structure | "name" => "deploy", "title" => "Deploy"}

    picker =
      Picker.panels([active], [
        %{structure: other, scope: :global},
        %{structure: structure, scope: :project}
      ])

    assert picker.kind == :panels

    assert labels(picker) == [
             "Test board  test-board  updated by reviewer",
             "available structures",
             "Deploy  deploy  global",
             "Test board  test-board  project"
           ]

    assert [
             {_, {:active, ^active}},
             {_, :header},
             {_, {:structure, "deploy"}},
             {_, {:structure, "test-board"}}
           ] =
             picker.items

    assert labels(Picker.panels([%{active | "updated_by" => nil}], [])) == [
             "Test board  test-board  updated by -"
           ]

    assert [{"no panels; ask the model to define one", :header}] = Picker.panels([], []).items

    detail =
      Picker.panel(%{
        active
        | "structure" => %{
            structure
            | "fields" => [
                %{"name" => "suite", "label" => "suite", "type" => "status", "unit" => nil}
              ]
          }
      })

    assert detail.kind == :panel
    assert labels(detail) == ["suite: -"]
  end

  test "panel detail lists gauge, sparkline, bar chart and table values" do
    fields = [
      %{"name" => "cov", "label" => "cov", "type" => "gauge"},
      %{"name" => "lat", "label" => "lat", "type" => "sparkline"},
      %{"name" => "fails", "label" => "fails", "type" => "bar_chart"},
      %{"name" => "files", "label" => "files", "type" => "table", "columns" => ["file", "ok"]}
    ]

    panel = %{
      "name" => "b",
      "structure" => %{"name" => "b", "title" => "B", "fields" => fields},
      "values" => %{
        "cov" => 82,
        "lat" => [1, 5],
        "fails" => [%{"label" => "core", "value" => 2}],
        "files" => [["a.exs", "yes"]]
      },
      "updated_by" => nil
    }

    assert labels(Picker.panel(panel)) == [
             "cov: 82%",
             "lat: 1 5",
             "fails:",
             "  core 2",
             "files:",
             "  file | ok",
             "  a.exs | yes"
           ]
  end

  test "panel actions are selectable by label after the fields" do
    panel = %{
      "name" => "ci",
      "structure" => %{
        "name" => "ci",
        "title" => "CI",
        "fields" => [%{"name" => "suite", "label" => "Suite", "type" => "status"}],
        "actions" => [
          %{"name" => "retry", "label" => "Retry CI", "tool" => "ci", "arguments" => %{}},
          %{"name" => "refresh", "label" => "Refresh CI", "tool" => "ci", "arguments" => %{}}
        ]
      },
      "values" => %{"suite" => "fail"}
    }

    picker = Picker.panel(panel)
    assert labels(picker) == ["Suite: fail", "Retry CI", "Refresh CI"]

    retry = Picker.move(picker, :down)
    assert Picker.selected_value(retry) == {:action, "retry"}
    assert retry |> Picker.move(:down) |> Picker.selected_value() == {:action, "refresh"}
  end

  test "messages select the newest entry and movement clamps" do
    picker = Picker.messages([{"user  a", "1"}, {"assistant  b", "2"}, {"user  c", "3"}])
    assert picker.kind == :messages
    assert Picker.selected_value(picker) == "3"
    assert picker |> Picker.move(:down) |> Picker.selected_value() == "3"

    top = Enum.reduce(1..5, picker, fn _, p -> Picker.move(p, :up) end)
    assert Picker.selected_value(top) == "1"
  end

  test "models group under a provider header and select the current model" do
    models = [
      %{spec: "openai:a", name: "A"},
      %{spec: "anthropic:b", name: "B"},
      %{spec: "anthropic:c", name: "C"}
    ]

    picker = Picker.models(models, "anthropic:c")
    assert picker.kind == :models

    assert labels(picker) == ["Anthropic", "  B", "  C", "OpenAI", "  A"]
    assert Picker.selected_value(picker) == "anthropic:c"
    assert Picker.selected_value(Picker.models(models, "gone:x")) == "anthropic:b"
  end

  test "provider headers are coloured by provider, model rows are not" do
    picker = Picker.models([%{spec: "anthropic:b", name: "B"}], nil)

    assert [
             {%Text{lines: [%Line{spans: [header]}]}, :header},
             {%Text{lines: [%Line{spans: [row]}]}, "anthropic:b"}
           ] =
             picker.items

    assert %Span{style: %Style{fg: {:rgb, 215, 119, 87}, modifiers: [:bold]}} = header
    assert %Span{style: %Style{}} = row
  end

  test "models are sorted by name inside their provider" do
    models = [
      %{spec: "anthropic:z", name: "Zulu"},
      %{spec: "anthropic:a", name: "alpha"},
      %{spec: "anthropic:m", name: "Mike"}
    ]

    assert labels(Picker.models(models, nil)) == ["Anthropic", "  alpha", "  Mike", "  Zulu"]
  end

  test "moving in a model picker never lands on a header" do
    models = [%{spec: "openai:a", name: "A"}, %{spec: "anthropic:b", name: "B"}]
    picker = Picker.models(models, nil)
    assert Picker.selected_value(picker) == "anthropic:b"

    down = Picker.move(picker, :down)
    assert Picker.selected_value(down) == "openai:a"
    assert Picker.selected_value(Picker.move(down, :down)) == "openai:a"

    up = Picker.move(down, :up)
    assert Picker.selected_value(up) == "anthropic:b"
    assert Picker.selected_value(Picker.move(up, :up)) == "anthropic:b"
  end

  test "model rows show the context window only when LLMDB knows the model" do
    known = Picker.models([%{spec: "anthropic:claude-haiku-4-5-20251001", name: "Haiku"}], nil)
    assert labels(known) == ["Anthropic", "  Haiku  200k"]

    unknown = Picker.models([%{spec: "openai:not-a-model", name: "Mystery"}], nil)
    assert labels(unknown) == ["OpenAI", "  Mystery"]
  end

  test "filtering models keeps only the headers of matching providers" do
    models = [%{spec: "openai:gpt", name: "GPT"}, %{spec: "anthropic:claude", name: "Claude"}]
    picker = Picker.models(models, nil)

    filtered = Picker.filter(picker, "cla")
    assert labels(filtered) == ["Anthropic", "  Claude"]
    assert Picker.selected_value(filtered) == "anthropic:claude"

    assert Picker.filter(picker, "openai") |> Picker.selected_value() == "openai:gpt"
    assert Picker.filter(picker, "zz") |> Picker.selected_value() == nil

    widened =
      picker
      |> Picker.filter("cla")
      |> Picker.filter(:backspace)
      |> Picker.filter(:backspace)
      |> Picker.filter(:backspace)

    assert labels(widened) == ["Anthropic", "  Claude", "OpenAI", "  GPT"]
    assert Picker.selected_value(widened) == "anthropic:claude"
  end

  test "typing filters labels case-insensitively and backspace widens again" do
    sessions = [
      %{
        id: "aaaaaaaa",
        root_session_id: "r",
        model: "openai:gpt",
        updated_at: ~U[2026-10-06 18:05:00Z]
      },
      %{
        id: "bbbbbbbb",
        root_session_id: "r",
        model: "anthropic:claude",
        updated_at: ~U[2026-10-05 09:00:00Z]
      }
    ]

    picker = Picker.sessions(sessions)

    filtered = Picker.filter(picker, "g")
    assert filtered.query == "g"
    assert labels(filtered) == ["aaaaaaaa  openai:gpt  2026-10-06 18:05"]
    assert Picker.selected_value(filtered) == "aaaaaaaa"

    none = Picker.filter(filtered, "z")
    assert none.items == []
    assert Picker.selected_value(none) == nil

    widened = none |> Picker.filter(:backspace) |> Picker.filter(:backspace)

    assert widened.query == ""
    assert widened.items == picker.items
  end

  test "mcp tools filter on their text and toggle in both lists" do
    tools = [
      %{name: "delete", description: "Deletes a doc", enabled: true},
      %{name: "search", description: "Searches docs", enabled: true}
    ]

    picker = Picker.mcp_tools("docs", tools)
    assert picker.kind == :mcp_tools
    assert picker.server == "docs"

    assert Enum.map(picker.items, &Picker.plain(elem(&1, 0))) == [
             "[x] delete  Deletes a doc",
             "[x] search  Searches docs"
           ]

    toggled = picker |> Picker.filter("sea") |> Picker.toggle_tool()
    assert [{label, %{name: "search", enabled: false}}] = toggled.items
    assert Picker.plain(label) == "[ ] search  Searches docs"
    assert Picker.plain(elem(Enum.at(toggled.all, 1), 0)) == "[ ] search  Searches docs"
    assert Picker.toggle_tool(Picker.mcp_tools("docs", [])).items == []
  end

  test "skills show their on/off state and collapse wrapped descriptions" do
    skills = [
      %Yach.Skill{name: "alpha", description: "First", enabled: true},
      %Yach.Skill{name: "beta", description: "Wrapped\ndescription", enabled: false}
    ]

    picker = Picker.skills(skills, %{})
    assert picker.kind == :skills
    assert Enum.map(picker.items, &elem(&1, 1)) == skills
    assert labels(picker) == ["[x] alpha  never  First", "[ ] beta  never  Wrapped description"]
  end

  test "skills sort by total loads, then name, and show their stats" do
    skills = for name <- ["a", "b", "c"], do: %Yach.Skill{name: name, description: name}
    now = DateTime.utc_now()

    stats = %{
      "b" => %{model: 2, user: 1, last_at: now},
      "c" => %{model: 3, user: 0, last_at: DateTime.add(now, -3, :day)}
    }

    assert labels(Picker.skills(skills, stats)) == [
             "[x] b  2 model · 1 user · last today  b",
             "[x] c  3 model · 0 user · last 3d ago  c",
             "[x] a  never  a"
           ]
  end

  test "an mcp server that needs sign-in is labelled with its status" do
    server = %{
      id: "linear",
      scope: :global,
      status: :needs_auth,
      reason: "sign-in required",
      enabled: true,
      tool_count: 0,
      disabled_count: 0,
      lifecycle: :lazy,
      warnings: [],
      auth: :signed_out
    }

    assert [label] = labels(Picker.mcp([server]))
    assert label =~ "linear  global  needs_auth  0 tools  sign-in required"
  end

  describe "agents" do
    setup do
      member = fn handle, agent, parent, status, cost ->
        %{
          handle: handle,
          session_id: "s-" <> handle,
          agent: agent,
          color: "#ff8800",
          parent: parent,
          status: status,
          usage: %{cost: cost, input_tokens: 0, output_tokens: 0}
        }
      end

      roster = [
        member.("engineer-1", "engineer", :root, :idle, nil),
        member.("lead-1", "lead", :root, :generating, 1.5),
        member.("engineer-2", "engineer", "lead-1", :stopped, nil)
      ]

      %{roster: roster}
    end

    test "list the root, then active and idle members under headers", %{roster: roster} do
      [idle, lead, stopped] = roster
      picker = Picker.agents(roster)
      assert picker.kind == :agents
      assert picker.selected == 0

      assert Enum.map(picker.items, &elem(&1, 1)) == [
               :root,
               :header,
               lead,
               :header,
               idle,
               stopped
             ]

      assert labels(picker) == [
               "root",
               "active (1)",
               "lead-1 (lead) generating $1.50",
               "idle / finished (2)",
               "engineer-1 (engineer) idle $-",
               "engineer-2 (engineer) stopped $-  under lead-1"
             ]
    end

    test "paint the handle in its agent's color and the status by state", %{roster: roster} do
      [_root, _header, {%{lines: [line]}, _lead} | _rest] = Picker.agents(roster).items
      [handle, _agent, status | _cost] = line.spans
      assert handle.style.fg == {:rgb, 255, 136, 0}
      assert status.style.fg == :yellow
    end

    test "filtering keeps only the headers of matching sections", %{roster: roster} do
      picker = Picker.filter(Picker.agents(roster), "engineer-")
      assert labels(picker) |> hd() == "idle / finished (2)"
      assert picker.selected == 1
    end
  end

  test "an empty picker has no selected value" do
    assert Picker.selected_value(Picker.messages([])) == nil
    assert Picker.selected_value(Picker.sessions([])) == nil
  end
end
