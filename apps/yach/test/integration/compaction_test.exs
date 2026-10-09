defmodule Yach.Integration.CompactionTest do
  use Yach.LiveCase

  alias Yach.Event
  alias Yach.Session
  alias Yach.Session.Compaction
  alias Yach.Sessions

  @moduletag :integration
  @moduletag :capture_log
  @moduletag timeout: 240_000

  setup do
    previous = Application.get_env(:yach, :compaction)

    on_exit(fn ->
      if is_nil(previous) do
        Application.delete_env(:yach, :compaction)
      else
        Application.put_env(:yach, :compaction, previous)
      end
    end)

    Application.put_env(:yach, :compaction, tail_tokens: 50)
    :ok
  end

  describe "Anthropic" do
    @describetag skip: System.get_env("ANTHROPIC_API_KEY") in [nil, ""]

    @tag :tmp_dir
    test "manual compaction keeps a non-empty summary and accepts consecutive user messages", %{
      tmp_dir: cwd
    } do
      {:ok, id} = Sessions.start(cwd: cwd, model: "anthropic:claude-haiku-4-5-20251001")
      on_exit(fn -> Sessions.stop(id) end)

      first =
        run_turn(
          id,
          "Describe a small garden with blue flowers, a wooden bench, a stone path, and a rain " <>
            "barrel in at least 150 words. Discuss how each feature fits into the garden and " <>
            "how to maintain it. Reply in text only. Do not call tools or write any files."
        )

      assert List.last(first).data.outcome == :completed
      assert Compaction.estimate(List.last(Session.history(id))) > 50
      second = run_turn(id, "Reply only OK.")
      assert List.last(second).data.outcome == :completed

      assert :ok = Session.subscribe(id)
      assert :ok = Session.compact(id, nil)

      assert_receive %Event{
                       session_id: ^id,
                       type: :compaction_started,
                       data: %{reason: :manual}
                     },
                     60_000

      assert_receive %Event{
                       session_id: ^id,
                       type: :compaction_finished,
                       data: %{reason: :manual, outcome: :ok}
                     },
                     60_000

      assert_receive %Event{session_id: ^id, type: :message, data: %{message: marker}}
      assert Compaction.marker?(marker)
      assert [_, summary] = Regex.run(~r/<summary>\n(.*?)\n<\/summary>/s, marker.message.content)
      assert String.trim(summary) != ""
      IO.puts("Anthropic compaction summary length: #{String.length(summary)} characters")

      assert_receive %Event{
        session_id: ^id,
        type: :status_changed,
        data: %{status: :idle}
      }

      refute_received %Event{session_id: ^id, type: :turn_started}
      refute_received %Event{session_id: ^id, type: :turn_finished}
      assert :ok = Session.unsubscribe(id)

      assert [summary_row, tail_start | _] = Compaction.model_view(Session.history(id))
      assert Compaction.marker?(summary_row)
      assert summary_row.message.role == :user
      assert tail_start.message.role == :user

      events = run_turn(id, "What are we planning? Reply in one short sentence.")
      assert List.last(events).data.outcome == :completed
    end
  end

  describe "OpenAI" do
    @describetag skip: System.get_env("OPENAI_API_KEY") in [nil, ""]

    @tag :tmp_dir
    test "manual compaction keeps a non-empty summary and accepts consecutive user messages", %{
      tmp_dir: cwd
    } do
      {:ok, id} = Sessions.start(cwd: cwd, model: "openai:gpt-4o-mini")
      on_exit(fn -> Sessions.stop(id) end)

      first =
        run_turn(
          id,
          "Describe a small garden with blue flowers, a wooden bench, a stone path, and a rain " <>
            "barrel in at least 150 words. Discuss how each feature fits into the garden and " <>
            "how to maintain it. Reply in text only. Do not call tools or write any files."
        )

      assert List.last(first).data.outcome == :completed
      assert Compaction.estimate(List.last(Session.history(id))) > 50
      second = run_turn(id, "Reply only OK.")
      assert List.last(second).data.outcome == :completed

      assert :ok = Session.subscribe(id)
      assert :ok = Session.compact(id, nil)

      assert_receive %Event{
                       session_id: ^id,
                       type: :compaction_started,
                       data: %{reason: :manual}
                     },
                     60_000

      assert_receive %Event{
                       session_id: ^id,
                       type: :compaction_finished,
                       data: %{reason: :manual, outcome: :ok}
                     },
                     60_000

      assert_receive %Event{session_id: ^id, type: :message, data: %{message: marker}}
      assert Compaction.marker?(marker)
      assert [_, summary] = Regex.run(~r/<summary>\n(.*?)\n<\/summary>/s, marker.message.content)
      assert String.trim(summary) != ""
      IO.puts("OpenAI compaction summary length: #{String.length(summary)} characters")

      assert_receive %Event{
        session_id: ^id,
        type: :status_changed,
        data: %{status: :idle}
      }

      refute_received %Event{session_id: ^id, type: :turn_started}
      refute_received %Event{session_id: ^id, type: :turn_finished}
      assert :ok = Session.unsubscribe(id)

      assert [summary_row, tail_start | _] = Compaction.model_view(Session.history(id))
      assert Compaction.marker?(summary_row)
      assert summary_row.message.role == :user
      assert tail_start.message.role == :user

      events = run_turn(id, "What are we planning? Reply in one short sentence.")
      assert List.last(events).data.outcome == :completed
    end
  end
end
