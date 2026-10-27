defmodule YachTui.UsageCommandTest do
  use ExUnit.Case, async: true

  alias ExRatatui.Event.Key
  alias ExRatatui.Frame
  alias YachTui.Model
  alias YachTui.View

  @total %{tokens: 1_200, cost: 0.5, plan_cost: 0.0, unpriced: 0, requests: 3}

  setup do
    {m, _effects} =
      Model.new("session-1", textarea: ExRatatui.textarea_new(), width: 80, height: 24)

    attach = %{
      info: %{id: "session-1", root_session_id: "session-1", model: "fake:m", cwd: "/tmp"},
      status: :idle,
      history: [],
      queue: []
    }

    {m, []} = Model.effect_result(m, :attach, attach)
    %{m: m}
  end

  test "/usage requests the weekly report", %{m: m} do
    ExRatatui.textarea_set_value(m.textarea, "/usage")
    assert {:noreply, _m, [{:usage_report, :week}]} = Model.handle_key(m, key("enter"))
  end

  test "report opens the view on the day tab", %{m: m} do
    {m, []} = Model.effect_result(m, {:usage_report, :week}, report())

    assert m.usage_view.tab == :day
    assert m.focus == :usage_view
  end

  test "arrow keys switch tabs and periods, esc closes", %{m: m} do
    {m, []} = Model.effect_result(m, {:usage_report, :week}, report())

    assert {:noreply, m, []} = Model.handle_key(m, key("right"))
    assert m.usage_view.tab == :model
    assert {:noreply, _m, [{:usage_report, :month}]} = Model.handle_key(m, key("down"))
    assert {:noreply, _m, [{:usage_report, :today}]} = Model.handle_key(m, key("up"))

    {m, []} = Model.effect_result(m, {:usage_report, :month}, report(period: :month))
    assert m.usage_view.tab == :model
    assert m.usage_view.report.period == :month

    assert {:noreply, m, []} = Model.handle_key(m, key("esc"))
    assert m.usage_view == nil
    assert m.focus == :input
  end

  test "renders at 80 columns", %{m: m} do
    home = System.user_home!()
    long = Path.join([home, "Development", String.duplicate("very-long-folder/", 6), "yach"])

    report =
      report(
        by_day: [{~D[2026-10-23], @total}],
        by_project: [{long, @total}]
      )

    {m, []} = Model.effect_result(m, {:usage_report, :week}, report)
    day = draw(m)
    assert day =~ "Day"
    assert day =~ "Project"
    assert day =~ "7d"
    assert day =~ "2026-10-23"
    assert day =~ "1k"
    assert day =~ "$0.5000"

    {:noreply, m, []} = Model.handle_key(m, key("left"))
    project = draw(m)
    assert project =~ "\u2026"
    assert project =~ "very-long-folder/yach"

    for line <- String.split(project, "\n"), do: assert(String.length(line) <= 80)
  end

  test "renders empty states", %{m: m} do
    {m, []} =
      Model.effect_result(
        m,
        {:usage_report, :week},
        report(totals: %{@total | requests: 0}, first_recorded: nil)
      )

    assert draw(m) =~ "No usage recorded yet"

    empty =
      report(totals: %{@total | requests: 0}, first_recorded: ~U[2026-10-01 12:00:00.000000Z])

    {m, []} = Model.effect_result(m, {:usage_report, :week}, empty)
    screen = draw(m)
    assert screen =~ "No usage in this period"
    assert screen =~ "recording since"
  end

  test "renders totals without rows", %{m: m} do
    {m, []} = Model.effect_result(m, {:usage_report, :today}, report(period: :today))
    assert draw(m) =~ "total"
  end

  defp report(fields \\ []) do
    Map.merge(
      %{
        period: :week,
        first_recorded: ~U[2026-10-01 12:00:00.000000Z],
        totals: @total,
        by_day: [],
        by_model: [],
        by_project: []
      },
      Map.new(fields)
    )
  end

  defp draw(m) do
    terminal = ExRatatui.init_test_terminal(80, 24)
    :ok = ExRatatui.draw(terminal, View.render(m, %Frame{width: 80, height: 24}))
    ExRatatui.get_buffer_content(terminal)
  end

  defp key(code), do: %Key{code: code, kind: "press", modifiers: []}
end
