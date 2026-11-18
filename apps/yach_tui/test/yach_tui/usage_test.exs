defmodule YachTui.UsageTest do
  use ExUnit.Case, async: true

  alias Sycophant.Message
  alias Yach.Store.Message, as: Row
  alias YachTui.Usage

  @anthropic "anthropic:claude-sonnet-4-5"

  defp assistant(id, usage),
    do: %Row{id: id, message: %{Message.assistant("ok") | metadata: %{"usage" => usage}}}

  defp marker(id) do
    %Row{
      id: id,
      message: %{Message.user("summary") | metadata: %{"compaction" => %{"first_kept_id" => nil}}}
    }
  end

  test "sums cost and cache tokens, keeps the latest context and the model window" do
    rows = [
      %Row{id: "u1", message: Message.user("hi")},
      assistant("a1", %{
        "input_tokens" => 1000,
        "output_tokens" => 50,
        "cache_read_input_tokens" => 800,
        "cache_creation_input_tokens" => 100,
        "total_cost" => 0.01
      }),
      assistant("a2", %{
        "input_tokens" => 1200,
        "output_tokens" => 100,
        "cache_read_input_tokens" => 1000,
        "total_cost" => 0.02
      })
    ]

    usage = Usage.from_history(rows, @anthropic)

    assert_in_delta usage.cost, 0.03, 1.0e-9
    assert usage.context == 1300
    assert usage.window == 200_000
    assert Usage.cache_hit_rate(usage) == 82
    assert Usage.context_percent(usage) == 1
  end

  test "counts cache reads inside input_tokens" do
    usage =
      Usage.from_history(
        [
          assistant("a1", %{
            "input_tokens" => 1000,
            "output_tokens" => 10,
            "cache_read_input_tokens" => 250
          })
        ],
        "openai:gpt-4o-mini"
      )

    assert usage.context == 1010
    assert usage.cost == nil
    assert Usage.cache_hit_rate(usage) == 25
  end

  test "keeps the plan limits the latest response reported" do
    limited = fn id, limits ->
      %Row{
        id: id,
        message: %{
          Message.assistant("ok")
          | metadata: %{"usage" => %{"input_tokens" => 1}, "plan_limits" => limits}
        }
      }
    end

    usage = Usage.from_history([limited.("a1", %{"5h" => 30, "7d" => 10})], "fake:m")
    assert usage.limits == %{"5h" => 30, "7d" => 10}

    assert Usage.add(usage, limited.("a2", %{"5h" => 31}), "fake:m").limits == %{"5h" => 31}
    assert Usage.add(usage, assistant("a3", %{"input_tokens" => 1}), "fake:m").limits == nil
  end

  test "a compaction marker clears the measured context and rows count once" do
    usage =
      Usage.from_history(
        [assistant("a1", %{"input_tokens" => 10, "total_cost" => 1.0})],
        "fake:m"
      )

    assert usage.window == nil
    assert Usage.context_percent(usage) == nil
    assert Usage.add(usage, assistant("a1", %{"total_cost" => 1.0}), "fake:m") == usage

    cleared = Usage.add(usage, marker("m"), "fake:m")
    assert cleared.context == nil
    assert cleared.cost == 1.0
  end

  test "nothing reported means nothing known" do
    usage = Usage.from_history([%Row{id: "u1", message: Message.user("hi")}], "fake:m")
    assert {usage.cost, usage.context, Usage.cache_hit_rate(usage)} == {nil, nil, nil}
  end
end
