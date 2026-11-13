defmodule Yach.Usage do
  @moduledoc """
  Persistent usage history: one `Yach.Store.UsageRecord` per provider call.

  `Yach.Provider.request/5` records each successful call that reports usage,
  attributed to the call's kind, session and working directory. Model specs
  starting with `chatgpt:` or `claude:` are covered by a ChatGPT or Claude
  plan, so their cost is kept apart from real spend.

  `report/1` aggregates the history for a period. Days are local calendar
  days, computed by SQLite from the stored UTC timestamps.
  """

  import Ecto.Query
  require Logger

  alias Yach.Repo
  alias Yach.Session.Compaction
  alias Yach.Store.UsageRecord

  @type kind :: :turn | :compaction | :review
  @type attribution :: %{kind: kind(), session_id: String.t() | nil, cwd: Path.t()}
  @type period :: :today | :week | :month | :all

  @typedoc """
  Aggregated usage. `cost` is real spend and `plan_cost` the cost of plan
  calls; `unpriced` counts non-plan calls that reported no cost.
  """
  @type total :: %{
          tokens: non_neg_integer(),
          cost: float(),
          plan_cost: float(),
          unpriced: non_neg_integer(),
          requests: non_neg_integer()
        }

  @typedoc "A session's summed usage. `cost` is nil when no call reported one."
  @type session_total :: %{
          cost: float() | nil,
          input_tokens: non_neg_integer(),
          output_tokens: non_neg_integer()
        }

  @type report :: %{
          period: period(),
          first_recorded: DateTime.t() | nil,
          totals: total(),
          by_day: [{Date.t(), total()}],
          by_model: [{String.t(), total()}],
          by_project: [{Path.t(), total()}]
        }

  @doc """
  Stores one call's usage map (`Yach.Provider` metadata, string keys) under
  `attribution`. Skips empty usage and nil attribution. Never raises or
  exits: a failed write is logged without the usage values and still returns
  `:ok`, so the caller's request is unaffected.
  """
  @spec record(String.t(), map() | nil, attribution() | nil) :: :ok
  def record(_model, _usage, nil), do: :ok
  def record(_model, usage, _attribution) when usage == nil or usage == %{}, do: :ok

  def record(model, usage, attribution) do
    attrs =
      Map.merge(call_total(model, usage), %{
        session_id: attribution.session_id,
        cwd: attribution.cwd,
        model: model,
        kind: Atom.to_string(attribution.kind),
        cache_read_tokens: Map.get(usage, "cache_read_input_tokens", 0),
        cache_write_tokens: Map.get(usage, "cache_creation_input_tokens", 0),
        reasoning_tokens: Map.get(usage, "reasoning_tokens", 0),
        plan: String.starts_with?(model, ["chatgpt:", "claude:"])
      })

    case %UsageRecord{} |> UsageRecord.changeset(attrs) |> Repo.insert() do
      {:ok, _record} -> :ok
      {:error, changeset} -> Logger.warning("usage not recorded: #{inspect(changeset.errors)}")
    end

    :ok
  rescue
    error ->
      Logger.warning("usage not recorded: " <> inspect(error.__struct__))
      :ok
  catch
    kind, _reason ->
      Logger.warning("usage not recorded: #{kind}")
      :ok
  end

  @doc """
  Aggregates usage over `period`: today, the last 7 or 30 local days
  including today, or all time. Days are listed newest first; models and
  projects by cost, then tokens. `first_recorded` ignores the period.
  """
  @spec report(period()) :: report()
  def report(period) do
    scoped = scoped(period)

    %{
      period: period,
      first_recorded: Repo.one(from u in UsageRecord, select: min(u.inserted_at)),
      totals: scoped |> aggregate() |> Repo.one() |> total(),
      by_day:
        scoped
        |> group_by([u], fragment("date(?, 'localtime')", u.inserted_at))
        |> grouped(dynamic([u], fragment("date(?, 'localtime')", u.inserted_at)))
        |> Enum.map(fn {day, total} -> {Date.from_iso8601!(day), total} end)
        |> Enum.sort_by(&elem(&1, 0), {:desc, Date}),
      by_model: scoped |> group_by([u], u.model) |> grouped(dynamic([u], u.model)) |> by_cost(),
      by_project: scoped |> group_by([u], u.cwd) |> grouped(dynamic([u], u.cwd)) |> by_cost()
    }
  end

  @doc """
  One call's usage map (`Yach.Provider` metadata) as `record/3` counts it,
  for callers that keep running totals without reading the history.
  """
  @spec call_total(String.t(), map()) :: session_total()
  def call_total(model, usage) do
    %{
      cost: cost(usage["total_cost"]),
      input_tokens: Compaction.prompt_tokens(usage, model),
      output_tokens: Map.get(usage, "output_tokens", 0)
    }
  end

  @doc "Adds two totals; the cost stays nil only when both are."
  @spec add(session_total(), session_total()) :: session_total()
  def add(a, b) do
    %{
      cost: if(a.cost || b.cost, do: (a.cost || 0.0) + (b.cost || 0.0)),
      input_tokens: a.input_tokens + b.input_tokens,
      output_tokens: a.output_tokens + b.output_tokens
    }
  end

  @doc """
  Sums cost and tokens over every recorded call of each of `session_ids`,
  plan calls included. Every id gets an entry, zero when nothing was recorded.
  """
  @spec totals([String.t()]) :: %{String.t() => session_total()}
  def totals(session_ids) do
    found =
      from(u in UsageRecord,
        where: u.session_id in ^session_ids,
        group_by: u.session_id,
        select:
          {u.session_id,
           %{
             cost: sum(u.cost),
             input_tokens: sum(u.input_tokens),
             output_tokens: sum(u.output_tokens)
           }}
      )
      |> Repo.all()
      |> Map.new(fn {id, total} -> {id, %{total | cost: total.cost && total.cost / 1}} end)

    empty = %{cost: nil, input_tokens: 0, output_tokens: 0}
    Map.new(session_ids, &{&1, Map.get(found, &1, empty)})
  end

  defp scoped(:all), do: UsageRecord

  defp scoped(period) do
    where(
      UsageRecord,
      [u],
      fragment(
        "date(?, 'localtime') >= date('now', 'localtime', ?)",
        u.inserted_at,
        ^offset(period)
      )
    )
  end

  defp offset(:today), do: "-0 days"
  defp offset(:week), do: "-6 days"
  defp offset(:month), do: "-29 days"

  defp aggregate(query) do
    select(query, [u], %{
      tokens: sum(u.input_tokens + u.output_tokens),
      cost: fragment("sum(CASE WHEN ? THEN 0 ELSE ? END)", u.plan, u.cost),
      plan_cost: fragment("sum(CASE WHEN ? THEN ? ELSE 0 END)", u.plan, u.cost),
      unpriced: fragment("sum(CASE WHEN NOT ? AND ? IS NULL THEN 1 ELSE 0 END)", u.plan, u.cost),
      requests: count(u.id)
    })
  end

  defp grouped(query, key) do
    query
    |> aggregate()
    |> select_merge(^%{key: key})
    |> Repo.all()
    |> Enum.map(&{&1.key, total(&1)})
  end

  defp by_cost(rows), do: Enum.sort_by(rows, fn {_key, t} -> {t.cost, t.tokens} end, :desc)

  # SQLite returns NULL sums over no rows and integer sums when no float is involved.
  defp total(row) do
    %{
      tokens: row.tokens || 0,
      cost: (row.cost || 0) / 1,
      plan_cost: (row.plan_cost || 0) / 1,
      unpriced: row.unpriced || 0,
      requests: row.requests
    }
  end

  defp cost(value) when is_number(value), do: value / 1
  defp cost(_value), do: nil
end
