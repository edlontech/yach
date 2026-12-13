defmodule Yach.Models do
  @moduledoc """
  Chat models usable from this machine: tool-capable LLMDB models whose
  provider has credentials (OS keychain via `Yach.Auth.ApiKey`, app config or
  environment variables), followed by
  eligible ChatGPT plan models in account order, then, when signed in to a
  Claude plan, the tool-capable Anthropic models as `claude:` specs. The
  internal codex-auto-review model is excluded from the picker.
  """

  alias Yach.Auth.ChatGPT
  alias Yach.Auth.Claude

  require Logger

  @doc """
  Lists API-key models in LLMDB order, then eligible `chatgpt:` account models, then `claude:` plan models.

  With `refresh: true` the ChatGPT account models are listed again instead of
  read from the cache.
  """
  @spec available(keyword()) :: [%{spec: String.t(), name: String.t()}]
  def available(opts \\ []) do
    api_models =
      for provider <- LLMDB.providers(),
          configured?(provider.id),
          {_provider, id} <- candidates(provider.id),
          {:ok, model} <- [LLMDB.model(provider.id, id)],
          "#{provider.id}:#{id}" != "openai:codex-auto-review" do
        %{spec: "#{provider.id}:#{id}", name: model.name || id}
      end

    api_models ++ chat_gpt_models(opts[:refresh]) ++ claude_models()
  end

  @doc """
  Whether any provider has credentials. Unlike `available/0` it never lists
  ChatGPT account models, so it makes no network call.
  """
  @spec any_configured?() :: boolean()
  def any_configured? do
    chat_gpt_plan?() or claude_plan?() or
      Enum.any?(LLMDB.providers(), &(configured?(&1.id) and candidates(&1.id) != []))
  end

  @doc "Maps ChatGPT and Claude plan specs to their OpenAI and Anthropic LLMDB catalog specs."
  @spec catalog_spec(String.t()) :: String.t()
  def catalog_spec("chatgpt:" <> slug), do: "openai:" <> slug
  def catalog_spec("claude:" <> id), do: "anthropic:" <> id
  def catalog_spec(spec), do: spec

  @doc "The context window of a model spec in tokens, or nil when LLMDB does not know it."
  @spec context_window(String.t()) :: pos_integer() | nil
  def context_window(spec) do
    case LLMDB.model(catalog_spec(spec)) do
      {:ok, %{limits: %{context: window}}} when is_integer(window) -> window
      _ -> nil
    end
  end

  defp chat_gpt_models(refresh?) do
    cond do
      not chat_gpt_plan?() -> []
      refresh? -> eligible_chat_gpt_models(ChatGPT.refresh_models())
      true -> eligible_chat_gpt_models(ChatGPT.models())
    end
  end

  defp chat_gpt_plan?, do: match?({:signed_in, %{plan_usage?: true}}, ChatGPT.status())

  defp claude_plan?, do: match?({:signed_in, _}, Claude.status())

  defp claude_models do
    if claude_plan?() do
      for {_provider, id} <- candidates(:anthropic),
          {:ok, model} <- [LLMDB.model(:anthropic, id)],
          do: %{spec: "claude:" <> id, name: (model.name || id) <> " (Claude plan)"}
    else
      []
    end
  end

  defp candidates(provider),
    do: LLMDB.candidates(require: [chat: true, tools: true], scope: provider)

  defp eligible_chat_gpt_models(models) do
    eligible = MapSet.new(candidates(:openai), fn {_provider, slug} -> slug end)

    Enum.flat_map(models, fn %{slug: slug, display_name: name} ->
      if MapSet.member?(eligible, slug) do
        [%{spec: "chatgpt:" <> slug, name: name <> " (ChatGPT plan)"}]
      else
        Logger.debug("Skipping ChatGPT model absent from tool-capable LLMDB chat models: #{slug}")
        []
      end
    end)
  end

  defp configured?(provider) do
    case Sycophant.Credentials.resolve(provider) do
      {:ok, creds} when is_map(creds) -> Enum.any?(Map.values(creds), &present?/1)
      _ -> false
    end
  end

  # An exported but empty variable is not a credential.
  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(nil), do: false
  defp present?(_value), do: true
end
