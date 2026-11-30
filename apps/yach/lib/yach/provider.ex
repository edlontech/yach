defmodule Yach.Provider do
  @moduledoc "Sycophant request boundary for streamed session turns."

  alias Quiver.Error.StreamError
  alias Sycophant.Error.Provider.AuthenticationFailed
  alias Sycophant.Error.Provider.RateLimited
  alias Sycophant.Error.Provider.ServerError
  alias Sycophant.Error.Provider.SubscriptionError
  alias Sycophant.Error.Provider.Timeout
  alias Sycophant.Error.Unknown.Unknown
  alias Yach.Auth.Claude.Version
  alias Yach.Error.Provider.ChatGPT
  alias Yach.Error.Provider.Claude
  alias Yach.Error.Provider.RequestFailed
  alias Yach.Provider.PlanLimits

  @doc """
  Requests a completion, passing every stream chunk to `stream`.

  `opts` must carry `tools:`, the plain specs the session's snapshot exposes;
  only those are advertised to the model. `chatgpt:` models use the ChatGPT
  session's access token and `claude:` models the Claude plan's, which
  `Yach.Auth.Claude.Request` turns into a Claude Code request; other models
  keep their configured credentials.

  `session:` is a stable id for the conversation, used as the prompt cache
  key so consecutive turns hit the provider's cache. The ChatGPT plan route
  ignores the body key and routes by the `session_id` header instead, which
  Sycophant sends when the credentials carry `:session_id`. When
  `Yach.PromptCache.retention/1` is set for the model spec's provider prefix,
  it is sent as `cache_retention`.

  `reasoning_effort:` is sent only when LLMDB does not mark the model as
  non-reasoning. OpenAI and ChatGPT reasoning models on the Responses API
  also get `reasoning_summary: :auto` unless effort is `:none`. For Anthropic,
  setting effort raises `max_tokens` to the model's output limit (Sycophant
  defaults to 4096, and the thinking budget must fit below it). It also sets
  `reasoning_summary: :auto` because Claude Opus 4.7 and later otherwise
  return thinking blocks with empty text.

  `tool_choice:` optionally controls tool selection without changing the
  advertised tools. When nil or omitted, the provider's default applies.

  `usage:` attributes the call in the usage history: each successful call
  that reports usage is stored through `Yach.Usage.record/3` under the
  requested model spec. Without it nothing is recorded.

  When the response reports plan rate-limit usage (Claude and ChatGPT plans),
  the assistant message carries it as `metadata["plan_limits"]`, see
  `Yach.Provider.PlanLimits`.

  A connection failure while the response streams, which the HTTP client
  raises as `Quiver.Error.StreamError`, is returned as a request error.
  """
  @spec request(
          String.t(),
          String.t() | nil,
          [Sycophant.Message.t()],
          (Sycophant.StreamChunk.t() -> any()),
          tools: [Yach.Tool.specification()],
          tool_choice: :auto | :none | :any | {:tool, String.t()} | nil,
          session: String.t() | nil,
          reasoning_effort: Yach.Session.reasoning_effort() | nil,
          usage: Yach.Usage.attribution() | nil
        ) ::
          {:ok, Sycophant.Message.t()} | {:error, Yach.Error.Provider.RequestFailed.t()}
  def request(model, system_prompt, history, stream, opts) do
    result = dispatch(model, system_prompt, history, stream, opts, retention(model))

    with {:ok, message} <- result,
         do: Yach.Usage.record(model, message.metadata["usage"], opts[:usage])

    result
  end

  @max_retry_delay :timer.seconds(60)

  @doc """
  The wait in milliseconds before retry `attempt` (1-based) of a request that
  failed with `error`, or nil when the error is not transient.

  Rate limits, server errors, timeouts, connection failures and streams cut
  off mid-response are transient.
  A rate limit's `retry_after` is honored; the rest back off exponentially
  from 2s. Waits are capped at 60s.
  """
  @spec retry_delay(term(), pos_integer()) :: non_neg_integer() | nil
  def retry_delay(%RequestFailed{cause: %RateLimited{retry_after: seconds}}, _attempt)
      when is_number(seconds),
      do: min(round(seconds * 1000), @max_retry_delay)

  def retry_delay(%RequestFailed{cause: %struct{}}, attempt)
      when struct in [RateLimited, ServerError, Timeout, Unknown, StreamError],
      do: min(:timer.seconds(2 ** attempt), @max_retry_delay)

  def retry_delay(_error, _attempt), do: nil

  defp dispatch("chatgpt:" <> slug, system_prompt, history, stream, opts, extra) do
    with {:ok, token} <- Yach.Auth.ChatGPT.access_token(),
         {:error, %RequestFailed{cause: cause} = failed} <-
           generate(
             "openai:" <> slug,
             system_prompt,
             history,
             stream,
             opts,
             [credentials: chat_gpt_credentials(token, opts[:session])] ++ extra
           ) do
      {:error, %{failed | cause: chat_gpt_error(cause) || cause}}
    else
      {:error, %ChatGPT{} = cause} -> {:error, %RequestFailed{cause: cause}}
      {:ok, _message} = ok -> ok
    end
  end

  defp dispatch("claude:" <> id, system_prompt, history, stream, opts, extra) do
    with :ok <- claude_version(),
         {:ok, token} <- Yach.Auth.Claude.access_token(),
         {:error, %RequestFailed{cause: %AuthenticationFailed{}} = failed} <-
           generate(
             "anthropic:" <> id,
             system_prompt,
             history,
             stream,
             opts,
             [credentials: %{oauth_token: token}] ++ extra
           ) do
      {:error, %{failed | cause: %Claude{reason: :relogin}}}
    else
      {:error, %Claude{} = cause} -> {:error, %RequestFailed{cause: cause}}
      result -> result
    end
  end

  defp dispatch(model, system_prompt, history, stream, opts, extra),
    do: generate(model, system_prompt, history, stream, opts, extra)

  defp retention(model) do
    case Yach.PromptCache.retention(model) do
      nil -> []
      value -> [cache_retention: value]
    end
  end

  defp generate(model, system_prompt, history, stream, opts, extra) do
    messages = maybe_system(system_prompt) ++ history
    tools = opts |> Keyword.fetch!(:tools) |> Enum.map(&to_sycophant/1)

    opts =
      [tools: tools, stream: stream] ++
        tool_choice(opts[:tool_choice]) ++
        cache_key(opts[:session]) ++ reasoning_options(model, opts[:reasoning_effort]) ++ extra

    result = generate_text(model, messages, opts)
    limits = PlanLimits.take()

    case result do
      {:ok, response} ->
        assistant = response |> Sycophant.Response.messages() |> List.last()

        metadata =
          Map.merge(assistant.metadata || %{}, %{
            "usage" => usage_map(response.usage),
            "model" => response.model,
            "finish_reason" => to_string(response.finish_reason)
          })

        metadata = if limits, do: Map.put(metadata, "plan_limits", limits), else: metadata

        {:ok, %{assistant | metadata: metadata}}

      {:error, cause} ->
        {:error, %RequestFailed{cause: cause}}
    end
  end

  # Sycophant reads the response body lazily, so a stream cut off mid-response
  # raises from inside the call instead of returning an error.
  defp generate_text(model, messages, opts) do
    Sycophant.generate_text(model, messages, opts)
  rescue
    error in StreamError -> {:error, error}
  end

  defp tool_choice(nil), do: []
  defp tool_choice(choice), do: [tool_choice: choice]

  defp cache_key(nil), do: []
  defp cache_key(session), do: [cache_key: session]

  defp reasoning_options(model, level) do
    effort = if level, do: [reasoning_effort: level], else: []

    case LLMDB.model(model) do
      {:ok, %{capabilities: %{reasoning: %{enabled: false}}}} ->
        []

      {:ok,
       %{
         provider: :openai,
         capabilities: %{reasoning: %{enabled: true}},
         execution: %{text: %{wire_protocol: "openai_responses"}}
       }}
      when level != :none ->
        effort ++ [reasoning_summary: :auto]

      {:ok, %{provider: :anthropic, limits: %{output: max}}}
      when not is_nil(level) and is_integer(max) ->
        effort ++ [max_tokens: max, reasoning_summary: :auto]

      _ ->
        effort
    end
  end

  defp claude_version do
    case Version.override() do
      {:error, :invalid} -> {:error, %Claude{reason: :invalid_version}}
      _valid_or_unset -> :ok
    end
  end

  defp chat_gpt_credentials(token, nil), do: %{access_token: token}
  defp chat_gpt_credentials(token, session), do: %{access_token: token, session_id: session}

  @doc "Converts a plain `t:Yach.Tool.specification/0` into the provider's tool struct."
  @spec to_sycophant(Yach.Tool.specification()) :: Sycophant.Tool.t()
  def to_sycophant(spec), do: struct(Sycophant.Tool, Map.put(spec, :function, nil))

  defp chat_gpt_error(%SubscriptionError{code: code, request_id: id}),
    do: %ChatGPT{reason: subscription_reason(code), code: code, request_id: id}

  defp chat_gpt_error(%AuthenticationFailed{}), do: %ChatGPT{reason: :relogin}
  defp chat_gpt_error(_cause), do: nil

  defp subscription_reason("subscription_sharing_invalid_user"), do: :relogin

  defp subscription_reason("subscription_sharing_usage_limit_exceeded"), do: :usage_limit

  defp subscription_reason("subscription_sharing_user_not_eligible"), do: :not_eligible

  defp subscription_reason("subscription_sharing_usage_unavailable"), do: :unavailable

  defp subscription_reason(_code), do: :subscription

  defp maybe_system(nil), do: []
  defp maybe_system(prompt), do: [Sycophant.Message.system(prompt)]

  defp usage_map(nil), do: %{}

  defp usage_map(usage) do
    usage
    |> Map.from_struct()
    |> Enum.filter(fn {_key, value} -> is_number(value) end)
    |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
  end
end
