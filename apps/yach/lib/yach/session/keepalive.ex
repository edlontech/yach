defmodule Yach.Session.Keepalive do
  @moduledoc """
  Prompt-cache timing for a session's model, as `gen_statem` timeout actions.

  After a completed root turn the server opens a keepalive window and pings
  the provider every interval until the window ends, so the cached prefix
  stays warm while the user reads. Each successful model response also
  schedules the estimated cache expiry. The clock is passed in and nothing
  here sends a request; `Yach.Session.Server` runs the pings.
  """

  alias Yach.PromptCache

  @type action :: {{:timeout, :keepalive}, pos_integer(), :ping}

  @doc "When the keepalive window opened at `now` ends, or nil when pings are off for `model`."
  @spec window_end(String.t(), integer()) :: integer() | nil
  def window_end(model, now) do
    case PromptCache.keepalive(model) do
      {_interval, window} -> now + window
      :off -> nil
    end
  end

  @doc "The next ping, unless it would land after the window ending at `until`."
  @spec next_ping(String.t(), integer() | nil, integer()) :: [action()]
  def next_ping(_model, nil, _now), do: []

  def next_ping(model, until, now) do
    case PromptCache.keepalive(model) do
      {interval, _window} when now + interval <= until ->
        [{{:timeout, :keepalive}, interval, :ping}]

      _off_or_late ->
        []
    end
  end

  @doc "The timeout that marks the cache cold, or nil when `model` does not cache."
  @spec cache_expiry(String.t()) :: {{:timeout, :cache_cold}, pos_integer(), :cold} | nil
  def cache_expiry(model) do
    case PromptCache.ttl(model) do
      nil -> nil
      ttl -> {{:timeout, :cache_cold}, ttl, :cold}
    end
  end
end
