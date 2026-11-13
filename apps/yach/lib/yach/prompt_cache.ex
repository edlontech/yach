defmodule Yach.PromptCache do
  @moduledoc """
  Prompt cache behaviour from the `prompt_cache.*` settings.

    * `retention.anthropic` and `retention.openai` set Sycophant's
      `cache_retention` for models whose spec starts with that provider.
      `chatgpt:` models never get retention: Sycophant drops it on the
      ChatGPT plan route. `claude:` models use the Anthropic setting.
    * `keepalive_window` is how long an idle root session is kept warm after
      a completed turn. `0s` disables pings.
    * `keepalive_interval` is the time between pings, by default inside
      Anthropic's 5 minute TTL.

  Any configured retention turns pings off: `"1h"` and `"24h"` already cover
  the window, and `"none"` disables caching, so there is nothing to warm.
  """

  @default_ttl :timer.minutes(5)

  @doc "Configured retention for the model's provider, or nil."
  @spec retention(String.t()) :: String.t() | nil
  def retention("chatgpt:" <> _slug), do: nil
  def retention("claude:" <> id), do: retention("anthropic:" <> id)

  def retention(model) do
    case model |> String.split(":", parts: 2) |> hd() do
      provider when provider in ~w(anthropic openai) ->
        Yach.Settings.get("prompt_cache.retention." <> provider)

      _other ->
        nil
    end
  end

  @doc "Expected cache lifetime in ms after the last request, or nil when caching is disabled."
  @spec ttl(String.t()) :: pos_integer() | nil
  def ttl(model) do
    case retention(model) do
      "none" -> nil
      "1h" -> :timer.hours(1)
      "24h" -> :timer.hours(24)
      _ -> @default_ttl
    end
  end

  @doc "`{interval, window}` in ms for idle pings, or `:off`."
  @spec keepalive(String.t()) :: {pos_integer(), pos_integer()} | :off
  def keepalive(model) do
    window = Yach.Settings.get("prompt_cache.keepalive_window")

    if window > 0 and is_nil(retention(model)),
      do: {Yach.Settings.get("prompt_cache.keepalive_interval"), window},
      else: :off
  end
end
