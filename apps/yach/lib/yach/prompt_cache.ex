defmodule Yach.PromptCache do
  @moduledoc """
  Prompt cache settings from `config :yach, :prompt_cache`.

    * `:retention` maps a model spec prefix (the text before the first `:`)
      to Sycophant's `cache_retention`, for example
      `[anthropic: "1h", openai: "24h"]`. Default `[]`. `chatgpt:` models
      never get retention: Sycophant drops it on the ChatGPT plan route.
    * `:keepalive_window` is how long, in ms, an idle root session is kept
      warm after a completed turn. `0` disables pings. Default 15 minutes.
    * `:keepalive_interval` is the time, in ms, between pings. Default 270
      seconds, inside Anthropic's 5 minute TTL.

  Any configured retention turns pings off: `"1h"` and `"24h"` already cover
  the window, and `"none"` disables caching, so there is nothing to warm.
  """

  @default_ttl :timer.minutes(5)

  @doc "Configured retention for the model's provider, or nil."
  @spec retention(String.t()) :: String.t() | nil
  def retention("chatgpt:" <> _slug), do: nil

  def retention(model) do
    provider = model |> String.split(":", parts: 2) |> hd()

    Enum.find_value(config(:retention, []), fn {key, value} ->
      if to_string(key) == provider, do: value
    end)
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
    window = config(:keepalive_window, :timer.minutes(15))

    if window > 0 and is_nil(retention(model)),
      do: {config(:keepalive_interval, :timer.seconds(270)), window},
      else: :off
  end

  defp config(key, default),
    do: Keyword.get(Application.get_env(:yach, :prompt_cache, []), key, default)
end
