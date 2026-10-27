defmodule Yach.UsageReportTest do
  use Yach.DataCase

  alias Yach.Repo
  alias Yach.Store.UsageRecord
  alias Yach.Usage

  test "empty table yields zero totals" do
    assert %{
             period: :week,
             totals: %{tokens: 0, cost: +0.0, plan_cost: +0.0, unpriced: 0, requests: 0},
             by_day: [],
             by_model: [],
             by_project: [],
             first_recorded: nil
           } = Usage.report(:week)
  end

  test "groups by local day across midnight" do
    today = local_today()
    insert(at: local(today, {0, 10}), input_tokens: 1)
    insert(at: local(Date.add(today, -1), {23, 50}), input_tokens: 2)

    assert %{totals: %{tokens: 1}, by_day: [{^today, %{tokens: 1}}]} = Usage.report(:today)
    assert %{totals: %{tokens: 3}, by_day: [{^today, _}, {_yesterday, _}]} = Usage.report(:week)
  end

  test "period boundaries" do
    today = local_today()

    for {days_ago, tokens} <- [{0, 1}, {6, 10}, {7, 100}, {29, 1_000}, {30, 10_000}],
        do: insert(at: local(Date.add(today, -days_ago), {12, 0}), input_tokens: tokens)

    tokens = &Usage.report(&1).totals.tokens
    assert tokens.(:today) == 1
    assert tokens.(:week) == 11
    assert tokens.(:month) == 1_111
    assert tokens.(:all) == 11_111
  end

  test "splits real, plan and unpriced cost" do
    insert(model: "openai:a", cost: 1.0, input_tokens: 10, output_tokens: 1)
    insert(model: "chatgpt:b", plan: true, cost: 2.0, input_tokens: 20, output_tokens: 2)
    insert(model: "openai:c", cost: nil, input_tokens: 30, output_tokens: 3)

    assert %{tokens: 66, cost: 1.0, plan_cost: 2.0, unpriced: 1, requests: 3} =
             Usage.report(:all).totals
  end

  test "sorting" do
    today = local_today()
    insert(at: local(Date.add(today, -2), {12, 0}), model: "m:cheap", cwd: "/a", cost: 0.1)
    insert(at: local(today, {12, 0}), model: "m:pricey", cwd: "/b", cost: 5.0)
    insert(model: "m:free-big", cwd: "/c", cost: 0.0, input_tokens: 900)
    insert(model: "m:free-small", cwd: "/d", cost: 0.0, input_tokens: 9)

    report = Usage.report(:week)
    assert [{^today, _}, {older, _}] = report.by_day
    assert older == Date.add(today, -2)
    assert Enum.map(report.by_model, &elem(&1, 0)) == ~w(m:pricey m:cheap m:free-big m:free-small)
    assert Enum.map(report.by_project, &elem(&1, 0)) == ~w(/b /a /c /d)
  end

  test "first_recorded ignores the period" do
    at = local(Date.add(local_today(), -40), {12, 0})
    insert(at: at)

    assert %{by_day: [], by_model: [], by_project: [], first_recorded: ^at} = Usage.report(:week)
  end

  defp insert(opts) do
    Repo.insert!(%UsageRecord{
      cwd: Keyword.get(opts, :cwd, "/p"),
      model: Keyword.get(opts, :model, "openai:m"),
      kind: "turn",
      input_tokens: Keyword.get(opts, :input_tokens, 1),
      output_tokens: Keyword.get(opts, :output_tokens, 0),
      cost: Keyword.get(opts, :cost, 0.0),
      plan: Keyword.get(opts, :plan, false),
      inserted_at: Keyword.get_lazy(opts, :at, &DateTime.utc_now/0)
    })
  end

  defp local_today, do: :calendar.local_time() |> elem(0) |> Date.from_erl!()

  defp local(date, {hour, minute}) do
    [utc | _] = :calendar.local_time_to_universal_time_dst({Date.to_erl(date), {hour, minute, 0}})
    utc |> NaiveDateTime.from_erl!({0, 6}) |> DateTime.from_naive!("Etc/UTC")
  end
end
