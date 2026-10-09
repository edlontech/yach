defmodule YachTui.CompactionTest do
  use ExUnit.Case, async: true

  alias ExRatatui.Frame
  alias ExRatatui.Widgets.Paragraph
  alias Sycophant.Message
  alias YachTui.Model
  alias YachTui.Transcript
  alias YachTui.View

  test "history markers stay in chain order, collapse and expand, and cannot be forked" do
    text =
      "The conversation before this point was compacted. Summary:\n\n<summary>\nEarlier work\n</summary>"

    marker = %Yach.Store.Message{
      id: "c1",
      message: %Message{
        role: :user,
        content: text,
        metadata: %{
          "compaction" => %{
            "reason" => "auto",
            "tokens_before" => 152_000,
            "first_kept_id" => "a1"
          }
        }
      }
    }

    rows = [
      %Yach.Store.Message{id: "u1", message: Message.user("start")},
      marker,
      %Yach.Store.Message{id: "a1", message: %Message{role: :assistant, content: "done"}}
    ]

    t = Transcript.from_history(rows, 80, 24, true)
    assert Enum.map(t.entries, & &1.kind) == [:user, :compaction, :assistant]
    assert Enum.at(t.entries, 1).row_id == "c1"
    assert [{"user  start", "u1"}, {"assistant  done", "a1"}] = Transcript.fork_candidates(t)

    assert {%Paragraph{
              text: "▸ context compacted (auto, ~152k tokens)",
              style: %{modifiers: [:dim]}
            }, 1} = Enum.at(Transcript.items(t), 1)

    t = t |> Transcript.select(:up) |> Transcript.select(:up) |> Transcript.toggle_selected()
    assert {%Paragraph{text: expanded, wrap: true}, height} = Enum.at(Transcript.items(t), 1)
    assert expanded == "▾ context compacted\n" <> text
    assert height > 1

    t = Transcript.toggle_selected(t) |> Transcript.resize(20, 24)
    assert {%Paragraph{text: "▸ context compacted…"}, 1} = Enum.at(Transcript.items(t), 1)
  end

  test "live markers omit unknown token counts and survive turn finalization without duplicates" do
    {m, [:attach]} =
      Model.new("session-1", textarea: ExRatatui.textarea_new(), width: 80, height: 24)

    row = %Yach.Store.Message{
      id: "c1",
      message: %Message{
        role: :user,
        content: "<summary>\nEarlier work\n</summary>",
        metadata: %{
          "compaction" => %{"reason" => "manual", "tokens_before" => nil, "first_kept_id" => nil}
        }
      }
    }

    event = %Yach.Event{session_id: "session-1", type: :message, data: %{message: row}}
    {m, []} = Model.apply_event(m, event)
    {m, []} = Model.apply_event(m, event)

    {m, []} =
      Model.apply_event(m, %Yach.Event{
        session_id: "session-1",
        type: :turn_finished,
        data: %{outcome: :completed}
      })

    assert [%{kind: :compaction, row_id: "c1", expanded?: false}] = m.transcript.entries

    assert [{%Paragraph{text: "▸ context compacted (manual)"}, 1}] =
             Transcript.items(m.transcript)

    assert Transcript.fork_candidates(m.transcript) == []
  end

  test "compacting status is rendered without being inferred from compaction events" do
    {m, [:attach]} =
      Model.new("session-1", textarea: ExRatatui.textarea_new(), width: 80, height: 24)

    {m, []} =
      Model.apply_event(m, %Yach.Event{
        session_id: "session-1",
        type: :status_changed,
        data: %{status: :compacting}
      })

    assert m.status == :compacting

    for {type, data} <- [
          {:compaction_started, %{reason: "auto"}},
          {:compaction_finished, %{reason: "auto", outcome: :ok, tokens_before: 152_000}},
          {:compaction_finished, %{reason: "manual", outcome: :cancelled, tokens_before: nil}}
        ] do
      assert {^m, []} =
               Model.apply_event(m, %Yach.Event{session_id: "session-1", type: type, data: data})
    end

    terminal = ExRatatui.init_test_terminal(80, 24)
    :ok = ExRatatui.draw(terminal, View.render(m, %Frame{width: 80, height: 24}))
    screen = ExRatatui.get_buffer_content(terminal)
    assert screen =~ "compacting"
    refute screen =~ "generating"
  end

  test "failed compaction appends a notice without changing status" do
    {m, [:attach]} =
      Model.new("session-1", textarea: ExRatatui.textarea_new(), width: 80, height: 24)

    m = %{m | status: :compacting}

    event = %Yach.Event{
      session_id: "session-1",
      type: :compaction_finished,
      data: %{
        reason: "overflow",
        outcome: {:error, %RuntimeError{message: "provider down"}},
        tokens_before: nil
      }
    }

    assert {^m, []} = Model.apply_event(m, %{event | session_id: "old-session"})
    {m, []} = Model.apply_event(m, event)
    assert m.status == :compacting
    assert [%{kind: :notice, text: "compaction failed: provider down"}] = m.transcript.entries
  end

  test "a manual compaction runs the status clock from zero and stops it when finished" do
    {m, [:attach]} =
      Model.new("session-1", textarea: ExRatatui.textarea_new(), width: 80, height: 24)

    m = %{m | elapsed: 37}

    apply =
      &Model.apply_event(&2, %Yach.Event{
        session_id: "session-1",
        type: elem(&1, 0),
        data: elem(&1, 1)
      })

    {m, [{:timer, :start}]} = apply.({:compaction_started, %{reason: :manual}}, m)
    assert m.elapsed == 0
    assert is_integer(m.turn_started_at)
    {m, []} = Model.effect_result(m, {:timer, :start}, {:ok, :tref})

    {m, [{:timer, :stop}]} =
      apply.({:compaction_finished, %{reason: :manual, outcome: :ok, tokens_before: nil}}, m)

    assert m.turn_started_at == nil
  end

  test "auto compaction inside a turn leaves the turn clock alone" do
    {m, [:attach]} =
      Model.new("session-1", textarea: ExRatatui.textarea_new(), width: 80, height: 24)

    m = %{m | turn_started_at: 1, elapsed: 5, timer: :tref}

    apply =
      &Model.apply_event(&2, %Yach.Event{
        session_id: "session-1",
        type: elem(&1, 0),
        data: elem(&1, 1)
      })

    assert {^m, []} = apply.({:compaction_started, %{reason: :auto}}, m)

    assert {^m, []} =
             apply.({:compaction_finished, %{reason: :auto, outcome: :ok, tokens_before: 1}}, m)
  end
end
