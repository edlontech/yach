defmodule YachTui.TranscriptTest do
  use ExUnit.Case, async: true

  alias Sycophant.Message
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

      assert [%{kind: :assistant, dirty?: true, height: 1}] = t.entries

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
          Transcript.replace_open(t, row("u#{n}", Message.user("m#{n}")))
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

    test "finalize_turn drops collapsed reasoning and keeps expanded reasoning" do
      t =
        Transcript.from_history([], 40, 10, true)
        |> Transcript.append_delta(:reasoning, "keep")
        |> Transcript.select(:up)
        |> Transcript.toggle_selected()
        |> Transcript.replace_open(row("u1", Message.user("next")))
        |> Transcript.append_delta(:reasoning, "drop")
        |> Transcript.finalize_turn()

      assert Enum.map(t.entries, &{&1.kind, &1.text}) == [reasoning: "keep", user: "next"]
    end

    test "finalize_turn keeps the same entry selected when reasoning above it is dropped" do
      t =
        Transcript.from_history([], 60, 10, true)
        |> Transcript.replace_open(row("u1", Message.user("go")))
        |> Transcript.append_delta(:reasoning, "hmm")
        |> Transcript.tool_started(@read)
        |> Transcript.select(:up)

      t = Transcript.finalize_turn(t)
      assert Enum.map(t.entries, & &1.kind) == [:user, :tool]
      assert {t.selected, t.follow?} == {1, false}

      t = t |> Transcript.select(:up) |> Transcript.append_delta(:reasoning, "x")
      t = t |> Transcript.select(:down) |> Transcript.select(:down) |> Transcript.finalize_turn()
      assert {t.selected, t.follow?} == {nil, true}
    end

    test "notice appends a notice entry" do
      t = Transcript.notice(Transcript.from_history([], 40, 10, true), "cancelled")
      assert [%{kind: :notice, text: "cancelled"}] = t.entries
    end
  end

  describe "navigation" do
    setup do
      rows = for n <- 1..6, do: row("u#{n}", Message.user("m#{n}"))
      %{t: Transcript.from_history(rows, 40, 4, true)}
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

    test "fork_candidates lists persisted messages oldest first", %{t: t} do
      t = Transcript.notice(t, "note")
      assert [{"user  m1", "u1"} | _] = Transcript.fork_candidates(t)
      assert length(Transcript.fork_candidates(t)) == 6
    end
  end

  test "expanding a tool entry grows it and caps long results" do
    output = Enum.map_join(1..500, "\n", &"line #{&1}")

    t =
      Transcript.from_history([], 80, 10, true)
      |> Transcript.tool_started(@read)
      |> Transcript.tool_finished(@read, {:ok, output})

    assert [%{height: 1}] = t.entries

    t = t |> Transcript.select(:up) |> Transcript.toggle_selected()
    [{widget, height}] = Transcript.items(t)
    assert height == 1 + 1 + 200 + 1
    assert widget.text =~ "\u2026 300 more lines"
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

  test "resize re-measures entries for the new width" do
    t =
      Transcript.from_history(
        [row("u1", Message.user(String.duplicate("word ", 12)))],
        80,
        10,
        true
      )

    assert [%{height: 1}] = t.entries
    assert [%{height: 4}] = Transcript.resize(t, 20, 10).entries
  end

  defp row(id, message), do: %Yach.Store.Message{id: id, message: message}

  defp result(call, content, status) do
    message = Message.tool_result(call, content)
    %{message | metadata: Map.put(message.metadata, "status", status)}
  end
end
