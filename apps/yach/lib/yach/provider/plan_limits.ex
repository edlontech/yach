defmodule Yach.Provider.PlanLimits do
  @moduledoc """
  Tesla middleware that reads plan rate-limit usage from model responses.

  Claude plan responses carry `anthropic-ratelimit-unified-5h-utilization`
  and `-7d-utilization` (0 to 1); ChatGPT plan responses carry
  `x-codex-primary-used-percent` (the 5-hour window) and
  `x-codex-secondary-used-percent` (the weekly one), 0 to 100. Other
  responses carry neither and are left alone.

  Sycophant runs the request in the caller's process, so the parsed limits
  are kept in its process dictionary for `take/0`. `Yach.Provider` attaches
  them to the assistant message as `metadata["plan_limits"]`.
  """
  @behaviour Tesla.Middleware

  @headers [
    {"5h", "anthropic-ratelimit-unified-5h-utilization", 100},
    {"7d", "anthropic-ratelimit-unified-7d-utilization", 100},
    {"5h", "x-codex-primary-used-percent", 1},
    {"7d", "x-codex-secondary-used-percent", 1}
  ]

  @type t :: %{optional(String.t()) => non_neg_integer()}

  @impl Tesla.Middleware
  def call(env, next, _opts) do
    with {:ok, response} <- Tesla.run(env, next) do
      limits = parse(response.headers)
      if limits != %{}, do: Process.put(__MODULE__, limits)
      {:ok, response}
    end
  end

  @doc """
  Whole-percent usage per window (`"5h"`, `"7d"`) found in `headers`; empty
  when the response reports none.
  """
  @spec parse([{String.t(), String.t()}]) :: t()
  def parse(headers) do
    headers = Map.new(headers, fn {key, value} -> {String.downcase(key), value} end)

    for {window, name, scale} <- @headers,
        {value, _rest} <- [Float.parse(headers[name] || "")],
        into: %{},
        do: {window, round(value * scale)}
  end

  @doc "Removes and returns the limits the last response in this process reported."
  @spec take() :: t() | nil
  def take, do: Process.delete(__MODULE__)
end
