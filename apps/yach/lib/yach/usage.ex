defmodule Yach.Usage do
  @moduledoc """
  Persistent usage history: one `Yach.Store.UsageRecord` per provider call.

  `Yach.Provider.request/5` records each successful call that reports usage,
  attributed to the call's kind, session and working directory. Model specs
  starting with `chatgpt:` are covered by the ChatGPT plan, so their cost is
  kept apart from real spend.
  """

  require Logger

  alias Yach.Repo
  alias Yach.Session.Compaction
  alias Yach.Store.UsageRecord

  @type kind :: :turn | :compaction | :review
  @type attribution :: %{kind: kind(), session_id: String.t() | nil, cwd: Path.t()}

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
    attrs = %{
      session_id: attribution.session_id,
      cwd: attribution.cwd,
      model: model,
      kind: Atom.to_string(attribution.kind),
      input_tokens: Compaction.prompt_tokens(usage, model),
      output_tokens: Map.get(usage, "output_tokens", 0),
      cache_read_tokens: Map.get(usage, "cache_read_input_tokens", 0),
      cache_write_tokens: Map.get(usage, "cache_creation_input_tokens", 0),
      reasoning_tokens: Map.get(usage, "reasoning_tokens", 0),
      cost: cost(usage["total_cost"]),
      plan: String.starts_with?(model, "chatgpt:")
    }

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

  defp cost(value) when is_number(value), do: value / 1
  defp cost(_value), do: nil
end
