defmodule YachTui.TranscriptTest do
  use ExUnit.Case, async: true

  alias ExRatatui.Widgets.CodeBlock
  alias ExRatatui.Widgets.Markdown
  alias Sycophant.Message
  alias Sycophant.Message.Content.RedactedThinking
  alias Sycophant.Message.Content.Text
  alias Sycophant.Message.Content.Thinking
  alias Sycophant.ToolCall
  alias YachTui.Transcript

  @read %ToolCall{id: "c1", name: "read", arguments: %{"path" => "lib/a.ex"}}
  @bash %ToolCall{id: "c2", name: "bash", arguments: %{"command" => "ls"}}

  describe "from_history/4" do
    test "derives entries, pairs tool results and keeps row ids on messages" do
      rows = [
        row("u1", Message.user("read things")),
        row("a1", %Message{role: :assistant, content: "", tool_calls: [@read, @bash]}),
        row("r1", result(@read, "file body", "ok")),
        row("r2", result(@bash, "boom", "error")),
        row("a2", %Message{role: :assistant, content: "all done"})
      ]

      t = Transcript.from_history(rows, 80, 20, true)

      assert Enum.map(t.entries, &{&1.kind, &1.row_id, &1.status}) == [
               {:user, "u1", nil},
               {:tool, nil, :ok},
               {:tool, nil, :error},
               {:assistant, "a2", nil}
             ]

      assert Enum.at(t.entries, 1).result == "file body"
    end

    test "folds a prompt that carried armed skills to its typed text" do
      skilled = %{
        Message.user("<skill name=\"ponytail\">...</skill>\n\nsimplify")
        | metadata: %{"skills" => ["ponytail"], "prompt" => "simplify"}
      }

      t =
        Transcript.from_history(
          [row("u1", skilled), row("u2", Message.user("plain"))],
          80,
          20,
          true
        )

      assert Enum.map(t.entries, &{&1.kind, &1.text}) == [
               user: "[skill: ponytail] simplify",
               user: "plain"
             ]

      live =
        Transcript.replace_open(Transcript.from_history([], 80, 20, true), row("u3", skilled))

      assert [%{kind: :user, text: "[skill: ponytail] simplify"}] = live.entries
    end

    test "renders a job notice as a notice entry" do
      for {id, status, header} <- [
            {"j1", "exit 0", "job j1 finished: exit 0"},
            {"j3", "interrupted",
             "job j3 interrupted: the session restarted while it was running"}
          ] do
        message = %{
          Message.user("[#{header}]\nout")
          | metadata: %{"job" => %{"id" => id, "status" => status}}
        }

        notice = row("notice", message)
        history = Transcript.from_history([notice], 80, 20, true)
        live = Transcript.replace_open(Transcript.from_history([], 80, 20, true), notice)

        for t <- [history, live] do
          assert [%{kind: :notice, text: ^header, row_id: "notice"}] = t.entries
          assert [{%{text: ^header}, 1}] = Transcript.items(t)
        end
      end
    end

    test "renders a persisted budget step line as a notice entry" do
      step = row("b1", %{Message.user("step 2 of 5") | metadata: %{"budget" => true}})
      history = Transcript.from_history([step], 80, 20, true)
      live = Transcript.replace_open(Transcript.from_history([], 80, 20, true), step)

      for t <- [history, live] do
        assert [%{kind: :notice, text: "step 2 of 5", row_id: "b1"}] = t.entries
      end
    end

    test "hides a persisted context meter row" do
      meter = row("m1", %{Message.user("context: 13k tokens") | metadata: %{"meter" => true}})
      history = Transcript.from_history([meter], 80, 20, true)
      live = Transcript.replace_open(Transcript.from_history([], 80, 20, true), meter)

      for t <- [history, live], do: assert(t.entries == [])
    end

    test "keeps a user row without job metadata as a user entry" do
      user = row("u1", Message.user("[job j1 finished: exit 0]\nout"))
      history = Transcript.from_history([user], 80, 20, true)
      live = Transcript.replace_open(Transcript.from_history([], 80, 20, true), user)

      for t <- [history, live] do
        assert [%{kind: :user, text: "[job j1 finished: exit 0]\nout", row_id: "u1"}] =
                 t.entries
      end
    end

    test "shows persisted thinking before the answer and hides redacted thinking" do
      rows = [
        row("u1", Message.user("go")),
        row("a1", %Message{
          role: :assistant,
          content: [
            %Thinking{text: "step one"},
            %RedactedThinking{data: "opaque"},
            %Thinking{summary: "summary only"},
            %Text{text: "answer"}
          ]
        })
      ]

      t = Transcript.from_history(rows, 80, 20, true)

      assert Enum.map(t.entries, &{&1.kind, &1.text}) == [
               user: "go",
               reasoning: "step one\n\nsummary only",
               assistant: "answer"
             ]
    end

    test "marks tool calls without a result as interrupted" do
      rows = [
        row("u1", Message.user("go")),
        row("a1", %Message{role: :assistant, content: "on it", tool_calls: [@read]})
      ]

      t = Transcript.from_history(rows, 80, 20, true)

      assert Enum.map(t.entries, &{&1.kind, &1.status}) == [
               user: nil,
               assistant: nil,
               tool: :interrupted
             ]
    end

    test "keeps tool calls without a result pending while the session is busy" do
      rows = [
        row("u1", Message.user("go")),
        row("a1", %Message{role: :assistant, content: "", tool_calls: [@read]})
      ]

      t = Transcript.from_history(rows, 80, 20, false)

      assert Enum.map(t.entries, &{&1.kind, &1.status}) == [user: nil, tool: :pending]
      assert Transcript.items(t) |> List.last() |> elem(0) |> Map.fetch!(:text) =~ "running…"
    end
  end

  describe "streaming" do
    test "defers measurement while busy and measures dirty entries later" do
      t =
        Transcript.from_history([], 20, 10, true)
        |> Transcript.append_delta(:assistant, "hello")
        |> Transcript.append_delta(:assistant, String.duplicate(" word", 20))

      assert [%{kind: :assistant, dirty?: true, height: 2}] = t.entries

      t = Transcript.measure_dirty(t)
      assert [%{dirty?: false, height: height}] = t.entries
      assert height > 1
    end

    test "starts a new entry when the delta kind changes" do
      t =
        Transcript.from_history([], 40, 10, true)
        |> Transcript.append_delta(:reasoning, "hmm")
        |> Transcript.append_delta(:assistant, "hi")
        |> Transcript.append_delta(:assistant, " there")

      assert Enum.map(t.entries, &{&1.kind, &1.text}) == [reasoning: "hmm", assistant: "hi there"]
    end

    test "the persisted row replaces streamed text once" do
      user = row("u1", Message.user("hi"))
      assistant = row("a1", %Message{role: :assistant, content: "final text"})

      t =
        Transcript.from_history([], 40, 10, true)
        |> Transcript.replace_open(user)
        |> Transcript.append_delta(:assistant, "fin")
        |> Transcript.replace_open(assistant)
        |> Transcript.replace_open(assistant)
        |> Transcript.replace_open(user)

      assert Enum.map(t.entries, &{&1.kind, &1.text, &1.row_id}) == [
               {:user, "hi", "u1"},
               {:assistant, "final text", "a1"}
             ]
    end

    test "follows the bottom as entries grow" do
      t =
        Enum.reduce(1..6, Transcript.from_history([], 40, 4, true), fn n, t ->
          Transcript.notice(t, "m#{n}")
        end)

      assert t.scroll == 2
    end
  end

  describe "tools and turn end" do
    test "tracks a tool call from pending to its result" do
      t =
        Transcript.from_history([], 60, 10, true)
        |> Transcript.tool_started(@read)
        |> Transcript.tool_started(@bash)

      assert Enum.map(t.entries, & &1.status) == [:pending, :pending]

      assert Transcript.items(t) |> hd() |> elem(0) |> Map.fetch!(:text) =~
               "read lib/a.ex  running…"

      t =
        t
        |> Transcript.tool_finished(@read, {:ok, "body"})
        |> Transcript.tool_finished(@bash, {:error, %Yach.Error.Tool.Interrupted{name: "bash"}})

      assert [%{status: :ok, result: "body", duration_ms: ms}, %{status: :interrupted}] =
               t.entries

      assert is_integer(ms)

      t =
        Transcript.tool_finished(
          t,
          @bash,
          {:error, %Yach.Error.Tool.Failed{name: "bash", reason: "bad"}}
        )

      assert %{status: :error, result: result} = List.last(t.entries)
      assert result =~ "bad"
    end

    test "finalize_turn keeps collapsed and expanded reasoning" do
      t =
        Transcript.from_history([], 40, 10, true)
        |> Transcript.append_delta(:reasoning, "expanded")
        |> Transcript.select(:up)
        |> Transcript.toggle_selected()
        |> Transcript.replace_open(row("u1", Message.user("next")))
        |> Transcript.append_delta(:reasoning, "collapsed")
        |> Transcript.finalize_turn()

      assert Enum.map(t.entries, &{&1.kind, &1.text}) ==
               [reasoning: "expanded", user: "next", reasoning: "collapsed"]
    end

    test "finalize_turn keeps the selected entry selected" do
      t =
        Transcript.from_history([], 60, 10, true)
        |> Transcript.replace_open(row("u1", Message.user("go")))
        |> Transcript.append_delta(:reasoning, "hmm")
        |> Transcript.tool_started(@read)
        |> Transcript.select(:up)
        |> Transcript.finalize_turn()

      assert Enum.map(t.entries, & &1.kind) == [:user, :reasoning, :tool]
      assert {t.selected, t.follow?} == {2, false}
    end
  end

  describe "reasoning visibility" do
    test "hidden reasoning takes no rows, is skipped by selection and comes back when shown" do
      t =
        Transcript.from_history([], 40, 10, true)
        |> Transcript.replace_open(row("u1", Message.user("go")))
        |> Transcript.append_delta(:reasoning, "hmm")
        |> Transcript.tool_started(@read)
        |> Transcript.measure_dirty()
        |> Transcript.select(:up)
        |> Transcript.select(:up)

      assert t.selected == 1

      t = Transcript.set_reasoning(t, false)
      assert [_, %{kind: :reasoning, height: 0}, _] = t.entries
      assert {t.selected, t.follow?} == {nil, true}

      t = t |> Transcript.select(:up) |> Transcript.select(:up)
      assert t.selected == 0
      assert t |> Transcript.select(:down) |> Map.fetch!(:selected) == 2

      t = t |> Transcript.append_delta(:reasoning, "more") |> Transcript.measure_dirty()
      assert %{kind: :reasoning, height: 0} = List.last(t.entries)

      t = Transcript.set_reasoning(t, true)
      assert Enum.all?(t.entries, &(&1.height > 0))
    end
  end

  describe "styles" do
    test "user, assistant, reasoning and tool entries have distinct backgrounds" do
      t =
        Transcript.from_history([], 40, 10, true)
        |> Transcript.replace_open(row("u1", Message.user("go")))
        |> Transcript.append_delta(:reasoning, "hmm")
        |> Transcript.append_delta(:assistant, "ok")
        |> Transcript.tool_started(@read)

      [user | _] = widgets = Enum.map(Transcript.items(t), &elem(&1, 0))
      backgrounds = Enum.map(widgets, & &1.style.bg)

      refute nil in backgrounds
      assert backgrounds |> Enum.uniq() |> length() == 4
      assert user.block.borders == [:top]
    end

    test "styled entries pad one row above and below their text; notices do not" do
      t =
        Transcript.from_history([], 40, 10, true)
        |> Transcript.replace_open(row("u1", Message.user("go")))
        |> Transcript.tool_started(@read)
        |> Transcript.notice("note")

      assert Enum.map(t.entries, & &1.height) == [4, 3, 1]
    end

    test "tool entries are colored by status" do
      t =
        Transcript.from_history([], 40, 10, true)
        |> Transcript.tool_started(@read)
        |> Transcript.tool_started(@bash)
        |> Transcript.tool_finished(
          @bash,
          {:error, %Yach.Error.Tool.Failed{name: "bash", reason: "x"}}
        )

      [pending, failed] = Enum.map(Transcript.items(t), &elem(&1, 0).style.fg)
      assert pending != failed
    end

    test "a loaded skill is a padded, boxed entry with its own background" do
      t =
        Transcript.from_history([], 40, 10, true)
        |> Transcript.tool_started(@read)
        |> Transcript.skill_loaded("elixir", :user)

      [tool, skill] = Enum.map(Transcript.items(t), &elem(&1, 0))
      assert skill.text =~ "skill loaded  elixir  by you"
      assert skill.style.bg not in [nil, tool.style.bg]
      assert [_, %{kind: :skill, height: 3}] = t.entries
      assert Transcript.total_height(t) == 3 + 1 + 3 + 1
    end

    test "notice appends a notice entry" do
      t = Transcript.notice(Transcript.from_history([], 40, 10, true), "cancelled")
      assert [%{kind: :notice, text: "cancelled"}] = t.entries
    end

    test "an error notice renders on a red background" do
      t =
        Transcript.from_history([], 40, 10, true)
        |> Transcript.notice("note")
        |> Transcript.error("provider down")

      [note, error] = Enum.map(Transcript.items(t), &elem(&1, 0))
      assert note.style.bg == nil
      assert error.text == "provider down"
      assert error.style.bg == {:rgb, 150, 30, 30}
    end

    test "drop_open removes only the unpersisted streamed entries" do
      t =
        Transcript.from_history([], 40, 10, true)
        |> Transcript.notice("kept")
        |> Transcript.append_delta(:reasoning, "hmm")
        |> Transcript.append_delta(:assistant, "partial")
        |> Transcript.drop_open()

      assert [%{kind: :notice, text: "kept"}] = t.entries
    end
  end

  describe "navigation" do
    setup do
      t =
        Enum.reduce(
          1..6,
          Transcript.from_history([], 40, 4, true),
          &Transcript.notice(&2, "m#{&1}")
        )

      %{t: t}
    end

    test "selecting up stops following and down past the end resumes it", %{t: t} do
      t = Transcript.select(t, :up)
      assert {t.selected, t.follow?, t.scroll} == {5, false, 2}

      t = t |> Transcript.select(:up) |> Transcript.select(:up) |> Transcript.select(:up)
      assert {t.selected, t.scroll} == {2, 2}
      assert Transcript.select(t, :up).scroll == 1

      t = Enum.reduce(1..4, t, fn _, t -> Transcript.select(t, :down) end)
      assert {t.selected, t.follow?, t.scroll} == {nil, true, 2}
    end

    test "pages by viewport rows", %{t: t} do
      t = Transcript.select(t, :page_up)
      assert t.selected == 2
      assert Transcript.select(t, :page_up).selected == 0
      assert Transcript.select(t, :page_down).selected == 5
    end

    test "scrolling clamps to the content and follows again at the bottom", %{t: t} do
      assert {t.scroll, t.follow?} == {2, true}
      assert {Transcript.scroll(t, -1).scroll, Transcript.scroll(t, -1).follow?} == {1, false}
      assert Transcript.scroll(t, -5).scroll == 0
      assert Transcript.scroll(t, 5).scroll == 2
      assert Transcript.scroll(t, 5).follow?
      assert Transcript.scroll_to(t, 99).scroll == 2
      assert Transcript.scroll_to(t, -3).scroll == 0
      refute Transcript.scroll_to(t, 0).follow?
    end

    test "fork_candidates lists persisted messages oldest first" do
      rows = for n <- 1..6, do: row("u#{n}", Message.user("m#{n}"))
      t = rows |> Transcript.from_history(40, 4, true) |> Transcript.notice("note")
      assert [{"user  m1", "u1"} | _] = Transcript.fork_candidates(t)
      assert length(Transcript.fork_candidates(t)) == 6
    end
  end

  test "expanding a tool entry grows it and shows the tail of long results" do
    output = Enum.map_join(1..500, "\n", &"line #{&1}")

    t =
      Transcript.from_history([], 80, 10, true)
      |> Transcript.tool_started(@read)
      |> Transcript.tool_finished(@read, {:ok, output})

    assert [%{height: 9}] = t.entries
    [{collapsed, _height}] = Transcript.items(t)
    assert collapsed.text =~ "\u2026 495 earlier lines"
    assert collapsed.text =~ "line 500"
    refute collapsed.text =~ "\nline 495"

    t = t |> Transcript.select(:up) |> Transcript.toggle_selected()
    [{widget, height}] = Transcript.items(t)
    assert height == 1 + 1 + 1 + 200 + 1 + 1
    assert widget.text =~ "\u2026 300 earlier lines"
    assert widget.text =~ "line 500"
    refute widget.text =~ "line 300\n"
  end

  test "a start event for a call history already holds does not add a second entry" do
    t =
      Transcript.from_history(
        [row("a1", %Message{role: :assistant, content: "", tool_calls: [@read]})],
        80,
        10,
        false
      )

    t = Transcript.tool_started(t, @read)
    assert [%{kind: :tool, status: :pending, started_at: started}] = t.entries
    assert is_integer(started)

    t = Transcript.tool_finished(t, @read, {:ok, "body"})
    assert [%{kind: :tool, status: :ok, result: "body"}] = t.entries
  end

  test "a tool result loaded from history previews its tail like a live one" do
    output = Enum.map_join(1..12, "\n", &"line #{&1}") <> "\n"

    t =
      Transcript.from_history(
        [
          row("a1", %Message{role: :assistant, content: "", tool_calls: [@read]}),
          row("r1", result(@read, output, "ok"))
        ],
        80,
        10,
        true
      )

    [{collapsed, _height}] = Transcript.items(t)
    assert collapsed.text =~ "\u2026 7 earlier lines\nline 8\n"
    assert String.ends_with?(collapsed.text, "line 12")
  end

  test "streaming reasoning grows expanded and folds on toggle" do
    t =
      Transcript.from_history([], 40, 10, true)
      |> Transcript.append_delta(:reasoning, "step one")
      |> Transcript.append_delta(:reasoning, "\nstep two")
      |> Transcript.measure_dirty()

    assert [%{kind: :reasoning, expanded?: true, height: height}] = t.entries
    assert height > 3
    assert [{widget, ^height}] = Transcript.items(t)
    assert widget.content =~ "step one\nstep two"

    t = t |> Transcript.select(:up) |> Transcript.toggle_selected()
    assert [%{expanded?: false}] = t.entries
    assert [{widget, 3}] = Transcript.items(t)
    assert widget.text == "\u25b8 thinking: step two"

    t = t |> Transcript.append_delta(:reasoning, "\nstep three") |> Transcript.measure_dirty()
    assert [{widget, 3}] = Transcript.items(t)
    assert widget.text == "\u25b8 thinking: step three"
  end

  test "expanded reasoning renders as markdown, with fenced code as a highlighted block" do
    t =
      Transcript.from_history([], 60, 10, true)
      |> Transcript.append_delta(:reasoning, "**plan**\n\n```elixir\nx = 1\n```")
      |> Transcript.measure_dirty()

    assert [%{kind: :reasoning, expanded?: true, height: height}] = t.entries
    assert [{%Markdown{content: content}, prose_rows}, {code, code_rows}] = Transcript.items(t)
    assert content =~ "\u25be thinking"
    assert content =~ "**plan**"
    refute content =~ "```"
    assert %CodeBlock{content: "x = 1", language: "elixir"} = code
    assert code.block.title =~ "elixir"
    assert code.style.modifiers == []
    assert height == prose_rows + code_rows
    assert code_rows == 3
  end

  test "assistant fenced code renders as a highlighted block between markdown prose" do
    t =
      Transcript.from_history([], 60, 10, true)
      |> Transcript.append_delta(:assistant, "run:\n\n```\nmix test\n```\n\ndone")
      |> Transcript.measure_dirty()

    assert [%{kind: :assistant, height: height}] = t.entries

    assert [{%Markdown{content: "run:\n"}, 3}, {%CodeBlock{language: nil} = code, 3}, {outro, 3}] =
             Transcript.items(t)

    assert code.content == "mix test"
    assert code.block.title == nil
    assert %Markdown{content: "\ndone"} = outro
    assert height == 9
  end

  test "a prepared call is labelled with the tool that actually runs" do
    proxy = %ToolCall{id: "c3", name: "mcp", arguments: %{"call" => "fake__echo"}}

    t =
      Transcript.from_history([], 80, 10, true)
      |> Transcript.tool_started(proxy)
      |> Transcript.tool_prepared("c3", "fake__echo", %{"text" => "hi"})

    [{widget, _height}] = Transcript.items(t)
    assert widget.text =~ "fake__echo"
    refute widget.text =~ "mcp "
  end

  test "todo calls get a compact header per action" do
    for {arguments, header} <- [
          {%{"action" => "create", "subject" => "Write tests"}, "todo create: Write tests"},
          {%{"action" => "update", "id" => 3, "status" => "completed"},
           "todo update #3 \u2192 completed"},
          {%{"action" => "update", "id" => 3, "subject" => "x"}, "todo update #3  "},
          {%{"action" => "get", "id" => 2}, "todo get #2"},
          {%{"action" => "delete", "id" => 2}, "todo delete #2"},
          {%{"action" => "list", "status" => "pending"}, "todo list  "},
          {%{"action" => "clear"}, "todo clear"},
          {%{"action" => "create"}, "todo create  "},
          {%{}, "todo  "}
        ] do
      call = %ToolCall{id: "t", name: "todo", arguments: arguments}
      t = Transcript.tool_started(Transcript.from_history([], 80, 10, true), call)
      [{widget, _height}] = Transcript.items(t)
      assert widget.text =~ header, inspect(arguments)
    end
  end

  test "resize re-measures entries for the new width" do
    t =
      Transcript.notice(Transcript.from_history([], 80, 10, true), String.duplicate("word ", 12))

    assert [%{height: 1}] = t.entries
    assert [%{height: 3}] = Transcript.resize(t, 20, 10).entries
  end

  test "a user row with images shows its text, then one image item per picture" do
    png =
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="

    parts = [
      %Text{text: "look at shot.png"},
      %Sycophant.Message.Content.Image{data: png, media_type: "image/png"},
      %Sycophant.Message.Content.Image{data: Base.encode64("nope"), media_type: "image/gif"}
    ]

    t = Transcript.from_history([row("u1", Message.user(parts))], 80, 20, true)

    assert [%{kind: :user, text: "look at shot.png\n[image image/gif, 0 kB]"} = user] = t.entries
    # A 1x1 image at 80 columns wants 40 rows, capped at 20; the text box
    # takes a rule, a padding row, two lines and a padding row.
    assert user.height == 5 + 20

    assert [{%ExRatatui.Widgets.Paragraph{}, 5}, {%ExRatatui.Widgets.Image{}, 20}] =
             Transcript.items(t)

    list = Transcript.widget_list(%{t | selected: 0}, %ExRatatui.Style{})
    assert Enum.map(list.items, &elem(&1, 1)) == [5, 20, 1]

    assert [{_text, _}, {%ExRatatui.Widgets.Image{}, 5}] =
             t |> Transcript.resize(10, 20) |> Transcript.items()
  end

  test "pictures a tool returned show under a notice naming the tool" do
    png =
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="

    parts = [
      %Text{text: "[image from fake__shot]"},
      %Sycophant.Message.Content.Image{data: png, media_type: "image/png"}
    ]

    held =
      row("i1", %{Message.user(parts) | metadata: %{"tool_images" => %{"tool_call_id" => "c1"}}})

    history = Transcript.from_history([held], 80, 20, true)
    live = Transcript.replace_open(Transcript.from_history([], 80, 20, true), held)

    for t <- [history, live] do
      assert [%{kind: :notice, text: "image from fake__shot", row_id: "i1", height: 21}] =
               t.entries

      assert [{%ExRatatui.Widgets.Paragraph{}, 1}, {%ExRatatui.Widgets.Image{}, 20}] =
               Transcript.items(t)

      assert Transcript.fork_candidates(t) == []
    end
  end

  test "boxed entries get a gap row after them, notices do not" do
    t =
      [row("u1", Message.user("hi")), row("u2", Message.user("again"))]
      |> Transcript.from_history(40, 4, true)
      |> Transcript.notice("note")

    [user, _, _] = t.entries
    assert Transcript.total_height(t) == 2 * (user.height + 1) + 1

    list = Transcript.widget_list(%{t | selected: 2}, %ExRatatui.Style{})
    assert Enum.map(list.items, &elem(&1, 1)) == [user.height, 1, user.height, 1, 1]
    assert list.selected == 4
    assert list.scroll_offset == t.scroll
  end

  defp row(id, message), do: %Yach.Store.Message{id: id, message: message}

  defp result(call, content, status) do
    message = Message.tool_result(call, content)
    %{message | metadata: Map.put(message.metadata, "status", status)}
  end
end
