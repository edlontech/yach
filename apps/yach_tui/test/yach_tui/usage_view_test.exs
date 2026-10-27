defmodule YachTui.UsageViewTest do
  use ExUnit.Case, async: true

  alias YachTui.UsageView

  @total %{tokens: 1, cost: +0.0, plan_cost: +0.0, unpriced: 0, requests: 1}

  defp report(fields \\ []) do
    Map.merge(
      %{
        period: :week,
        first_recorded: nil,
        totals: @total,
        by_day: [],
        by_model: [],
        by_project: []
      },
      Map.new(fields)
    )
  end

  test "switch_tab wraps in both directions" do
    view = UsageView.new(report(), :day)

    assert UsageView.switch_tab(view, :right).tab == :model

    assert view |> UsageView.switch_tab(:right) |> UsageView.switch_tab(:right) |> Map.get(:tab) ==
             :project

    assert UsageView.switch_tab(view, :left).tab == :project
  end

  test "next_period wraps in both directions" do
    assert UsageView.next_period(:today, :down) == :week
    assert UsageView.next_period(:all, :down) == :today
    assert UsageView.next_period(:today, :up) == :all
    assert UsageView.next_period(:month, :up) == :week
  end

  test "new/2 keeps the given tab" do
    assert UsageView.new(report(), :project).tab == :project
  end

  test "rows follow the tab" do
    report =
      report(
        by_day: [{~D[2026-10-23], @total}],
        by_model: [{"openai:gpt-5", @total}],
        by_project: [{"/srv/app", @total}]
      )

    assert UsageView.rows(UsageView.new(report, :day), 30) == [{"2026-10-23", @total}]
    assert UsageView.rows(UsageView.new(report, :model), 30) == [{"openai:gpt-5", @total}]
    assert UsageView.rows(UsageView.new(report, :project), 30) == [{"/srv/app", @total}]
  end

  test "project labels shorten home and cut from the left" do
    home = System.user_home!()
    long = Path.join([home, "Development", String.duplicate("nested/", 10), "yach"])

    report =
      report(by_project: [{Path.join(home, "Development/edlon/yach"), @total}, {long, @total}])

    assert [{short, _}, {cut, _}] = UsageView.rows(UsageView.new(report, :project), 30)
    assert short == "~/Development/edlon/yach"
    assert String.length(cut) == 30
    assert cut =~ ~r"^….*nested/yach$"
  end

  test "format_cost marks unpriced and plan" do
    assert UsageView.format_cost(%{cost: 4.83, unpriced: 1, plan_cost: 0.0}) =~ "≥ $4.83"
    assert UsageView.format_cost(%{cost: 0.0, unpriced: 2, plan_cost: 0.0}) == "—"
    assert UsageView.format_cost(%{cost: 4.83, unpriced: 0, plan_cost: 0.0}) == "$4.83"
    assert UsageView.format_cost(%{cost: 1.0, unpriced: 0, plan_cost: 1.1}) =~ "$1.10 plan"
  end

  test "format_tokens" do
    assert UsageView.format_tokens(950) == "950"
    assert UsageView.format_tokens(310_000) == "310k"
    assert UsageView.format_tokens(1_200_000) == "1.2M"
  end
end
