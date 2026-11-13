defmodule Yach.UsageTest do
  use Yach.DataCase

  alias Yach.Repo
  alias Yach.Store.UsageRecord
  alias Yach.Usage

  @attribution %{kind: :turn, session_id: "s1", cwd: "/tmp/project"}

  test "records an openai call with input_tokens as stored input" do
    usage = %{
      "input_tokens" => 100,
      "output_tokens" => 20,
      "cache_read_input_tokens" => 40,
      "reasoning_tokens" => 5,
      "total_cost" => 0.01
    }

    assert :ok = Usage.record("openai:gpt-5", usage, @attribution)

    assert [record] = Repo.all(UsageRecord)

    assert %{
             model: "openai:gpt-5",
             kind: "turn",
             session_id: "s1",
             cwd: "/tmp/project",
             input_tokens: 100,
             output_tokens: 20,
             cache_read_tokens: 40,
             cache_write_tokens: 0,
             reasoning_tokens: 5,
             cost: 0.01,
             plan: false
           } = record
  end

  test "stores anthropic input_tokens as the full prompt without adding cache tokens again" do
    usage = %{
      "input_tokens" => 45,
      "cache_read_input_tokens" => 30,
      "cache_creation_input_tokens" => 5
    }

    assert :ok = Usage.record("anthropic:claude-x", usage, @attribution)

    assert [%{input_tokens: 45, cache_read_tokens: 30, cache_write_tokens: 5}] =
             Repo.all(UsageRecord)
  end

  test "flags chatgpt specs as plan" do
    assert :ok = Usage.record("chatgpt:gpt-5-codex", %{"input_tokens" => 1}, @attribution)
    assert [%{plan: true}] = Repo.all(UsageRecord)
  end

  test "stores nil cost when unpriced and converts integer cost to float" do
    assert :ok = Usage.record("openai:a", %{"input_tokens" => 1}, @attribution)
    assert :ok = Usage.record("openai:b", %{"input_tokens" => 1, "total_cost" => 1}, @attribution)

    costs = UsageRecord |> Repo.all() |> Map.new(&{&1.model, &1.cost})
    assert costs == %{"openai:a" => nil, "openai:b" => 1.0}
  end

  test "skips empty usage and missing attribution" do
    assert :ok = Usage.record("openai:m", nil, @attribution)
    assert :ok = Usage.record("openai:m", %{}, @attribution)
    assert :ok = Usage.record("openai:m", %{"input_tokens" => 1}, nil)
    assert Repo.all(UsageRecord) == []
  end

  test "never raises when the write fails" do
    usage = %{"input_tokens" => 987_654}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = Usage.record("openai:m", %{"input_tokens" => "oops"}, @attribution)
        assert :ok = Usage.record("openai:m", usage, %{kind: :turn, session_id: nil, cwd: nil})
      end)

    assert Repo.all(UsageRecord) == []
    assert log =~ "usage not recorded"
    refute log =~ "987654"
  end

  test "never exits when the repo is unavailable" do
    Mimic.stub(Yach.Repo, :insert, fn _changeset -> exit(:noproc) end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = Usage.record("openai:m", %{"input_tokens" => 1}, @attribution)
      end)

    assert log =~ "usage not recorded"
  end

  test "totals sums cost and tokens per session" do
    record = fn session, usage ->
      Usage.record("openai:m", usage, %{@attribution | session_id: session})
    end

    record.("a", %{"input_tokens" => 10, "output_tokens" => 2, "total_cost" => 0.25})
    record.("a", %{"input_tokens" => 5, "output_tokens" => 1, "total_cost" => 0.5})
    record.("b", %{"input_tokens" => 7, "output_tokens" => 3})
    record.("other", %{"input_tokens" => 100, "total_cost" => 9})

    assert Usage.totals(["a", "b", "none"]) == %{
             "a" => %{cost: 0.75, input_tokens: 15, output_tokens: 3},
             "b" => %{cost: nil, input_tokens: 7, output_tokens: 3},
             "none" => %{cost: nil, input_tokens: 0, output_tokens: 0}
           }
  end
end
