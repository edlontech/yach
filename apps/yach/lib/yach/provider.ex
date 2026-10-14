defmodule Yach.Provider do
  @moduledoc "Sycophant request boundary for streamed session turns."

  alias Sycophant.Error.Provider.AuthenticationFailed
  alias Sycophant.Error.Provider.SubscriptionError
  alias Yach.Error.Provider.ChatGPT
  alias Yach.Error.Provider.RequestFailed

  @doc """
  Requests a completion, passing every stream chunk to `stream`.

  `opts` must carry `tools:`, the plain specs the session's snapshot exposes;
  only those are advertised to the model. `chatgpt:` models use the ChatGPT
  session's access token; other models keep their configured credentials.
  """
  @spec request(
          String.t(),
          String.t() | nil,
          [Sycophant.Message.t()],
          (Sycophant.StreamChunk.t() -> any()),
          tools: [Yach.Tool.specification()]
        ) ::
          {:ok, Sycophant.Message.t()} | {:error, Yach.Error.Provider.RequestFailed.t()}
  def request("chatgpt:" <> slug, system_prompt, history, stream, opts) do
    with {:ok, token} <- Yach.Auth.ChatGPT.access_token(),
         {:error, %RequestFailed{cause: cause} = failed} <-
           generate("openai:" <> slug, system_prompt, history, stream, opts,
             credentials: %{access_token: token}
           ) do
      {:error, %{failed | cause: chat_gpt_error(cause) || cause}}
    else
      {:error, %ChatGPT{} = cause} -> {:error, %RequestFailed{cause: cause}}
      {:ok, _message} = ok -> ok
    end
  end

  def request(model, system_prompt, history, stream, opts),
    do: generate(model, system_prompt, history, stream, opts, [])

  defp generate(model, system_prompt, history, stream, opts, extra) do
    messages = maybe_system(system_prompt) ++ history
    tools = opts |> Keyword.fetch!(:tools) |> Enum.map(&to_sycophant/1)
    opts = [tools: tools, stream: stream] ++ extra

    case Sycophant.generate_text(model, messages, opts) do
      {:ok, response} ->
        assistant = response |> Sycophant.Response.messages() |> List.last()

        metadata =
          Map.merge(assistant.metadata || %{}, %{
            "usage" => usage_map(response.usage),
            "model" => response.model,
            "finish_reason" => to_string(response.finish_reason)
          })

        {:ok, %{assistant | metadata: metadata}}

      {:error, cause} ->
        {:error, %RequestFailed{cause: cause}}
    end
  end

  @doc "Converts a plain `Yach.Tool.specification/0` into the provider's tool struct."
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
