defmodule YachTui.Usage do
  @moduledoc """
  Session totals folded from persisted assistant rows: the cost paid so far,
  prompt tokens served from cache, and the context measured by the latest
  request. A compaction marker clears the measured context until the next
  response reports it again. Rows are counted once, by id.

  `limits` is the plan rate-limit usage (`"5h"`, `"7d"` in whole percent) the
  latest response reported, or nil when it reported none, as for models
  outside a Claude or ChatGPT plan.
  """

  alias Yach.Session.Compaction

  defstruct cost: nil,
            cache_read: 0,
            prompt: 0,
            context: nil,
            window: nil,
            limits: nil,
            seen: MapSet.new()

  @type t :: %__MODULE__{
          cost: float() | nil,
          cache_read: non_neg_integer(),
          prompt: non_neg_integer(),
          context: non_neg_integer() | nil,
          window: pos_integer() | nil,
          limits: %{optional(String.t()) => non_neg_integer()} | nil,
          seen: MapSet.t(String.t())
        }

  @doc "Folds a session's history for `model`."
  @spec from_history([Yach.Store.Message.t()], String.t()) :: t()
  def from_history(rows, model),
    do: Enum.reduce(rows, set_model(%__MODULE__{}, model), &add(&2, &1, model))

  @doc "Looks up the context window of `model`, keeping the totals."
  @spec set_model(t(), String.t()) :: t()
  def set_model(usage, model), do: %{usage | window: Yach.Models.context_window(model)}

  @doc "Adds one persisted row; only assistant rows with usage and compaction markers matter."
  @spec add(t(), Yach.Store.Message.t(), String.t()) :: t()
  def add(usage, %{id: id, message: message} = row, model) do
    reported = message.metadata["usage"]

    cond do
      MapSet.member?(usage.seen, id) ->
        usage

      Compaction.marker?(row) ->
        %{usage | context: nil, seen: MapSet.put(usage.seen, id)}

      message.role == :assistant and is_map(reported) and map_size(reported) > 0 ->
        %{
          usage
          | cost: add_cost(usage.cost, reported["total_cost"]),
            cache_read: usage.cache_read + Map.get(reported, "cache_read_input_tokens", 0),
            prompt: usage.prompt + Compaction.prompt_tokens(reported, model),
            context: Compaction.context_tokens(reported, model),
            limits: message.metadata["plan_limits"],
            seen: MapSet.put(usage.seen, id)
        }

      true ->
        usage
    end
  end

  @doc "Share of prompt tokens served from cache, in whole percent, or nil before any prompt."
  @spec cache_hit_rate(t()) :: non_neg_integer() | nil
  def cache_hit_rate(%__MODULE__{prompt: 0}), do: nil
  def cache_hit_rate(%__MODULE__{cache_read: read, prompt: prompt}), do: percent(read, prompt)

  @doc "Measured context as a share of the window, in whole percent, or nil when either is unknown."
  @spec context_percent(t()) :: non_neg_integer() | nil
  def context_percent(%__MODULE__{context: context, window: window})
      when is_integer(context) and is_integer(window),
      do: percent(context, window)

  def context_percent(_usage), do: nil

  defp add_cost(total, cost) when is_number(cost), do: (total || 0) + cost
  defp add_cost(total, _cost), do: total

  defp percent(part, whole), do: round(part * 100 / whole)
end
