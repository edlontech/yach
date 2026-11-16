defmodule YachTui.UsageView do
  @moduledoc """
  State of the `/usage` popup: the active tab over a `t:Yach.Usage.report/0`,
  plus the label and number formatting the view renders. Changing the period
  fetches a new report; the tab survives the reload.
  """

  defstruct tab: :day, report: nil

  @type tab :: :day | :model | :project
  @type t :: %__MODULE__{tab: tab(), report: Yach.Usage.report()}

  @tabs [:day, :model, :project]
  @periods [:today, :week, :month, :all]

  @doc "Shows `report` on `tab`."
  @spec new(Yach.Usage.report(), tab()) :: t()
  def new(report, tab), do: %__MODULE__{tab: tab, report: report}

  @doc "Moves to the neighbouring tab, wrapping around."
  @spec switch_tab(t(), :left | :right) :: t()
  def switch_tab(view, direction), do: %{view | tab: cycle(@tabs, view.tab, direction)}

  @doc "The period after (`:down`) or before (`:up`) `period`, wrapping around."
  @spec next_period(Yach.Usage.period(), :up | :down) :: Yach.Usage.period()
  def next_period(period, :down), do: cycle(@periods, period, :right)
  def next_period(period, :up), do: cycle(@periods, period, :left)

  @doc """
  The active tab's rows with display labels: ISO dates, model specs, or
  project paths with the home directory as `~`, cut from the left to
  `label_width`.
  """
  @spec rows(t(), pos_integer()) :: [{String.t(), Yach.Usage.total()}]
  def rows(%__MODULE__{tab: :day, report: report}, _width),
    do: Enum.map(report.by_day, fn {day, total} -> {Date.to_iso8601(day), total} end)

  def rows(%__MODULE__{tab: :model, report: report}, _width), do: report.by_model

  def rows(%__MODULE__{tab: :project, report: report}, width),
    do: Enum.map(report.by_project, fn {path, total} -> {project(path, width), total} end)

  @doc "Compact token count: `950`, `310k`, `1.2M`."
  @spec format_tokens(non_neg_integer()) :: String.t()
  def format_tokens(n) when n < 1_000, do: Integer.to_string(n)
  def format_tokens(n) when n < 1_000_000, do: "#{round(n / 1_000)}k"
  def format_tokens(n), do: "#{Float.round(n / 1_000_000, 1)}M"

  @doc """
  Real cost, prefixed `\u2265` when some calls had no price (`\u2014` when none
  did), followed by the plan cost when there is one.
  """
  @spec format_cost(Yach.Usage.total()) :: String.t()
  def format_cost(%{cost: cost, unpriced: unpriced, plan_cost: plan}) do
    real =
      cond do
        unpriced > 0 and cost == 0 -> "\u2014"
        unpriced > 0 -> "\u2265 " <> money(cost)
        true -> money(cost)
      end

    if plan > 0, do: real <> " (+#{money(plan)} plan)", else: real
  end

  # Matches the status line: sub-dollar amounts keep four decimals.
  defp money(amount) do
    decimals = if amount > 0 and amount < 1, do: 4, else: 2
    "$" <> :erlang.float_to_binary(amount / 1, decimals: decimals)
  end

  defp project(path, width) do
    home = System.user_home!()

    short =
      cond do
        path == home -> "~"
        String.starts_with?(path, home <> "/") -> "~" <> String.replace_prefix(path, home, "")
        true -> path
      end

    if String.length(short) > width,
      do: "\u2026" <> String.slice(short, -(width - 1), width - 1),
      else: short
  end

  defp cycle(list, current, direction) do
    step = if direction == :right, do: 1, else: -1
    Enum.at(list, rem(Enum.find_index(list, &(&1 == current)) + step, length(list)))
  end
end
