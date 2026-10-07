defmodule Yach.Models do
  @moduledoc """
  Chat models usable from this machine: tool-capable LLMDB models whose
  provider has credentials (app config or environment variables).
  """

  @doc "Lists `%{spec: \"provider:id\", name: display_name}` in LLMDB provider and model order."
  @spec available() :: [%{spec: String.t(), name: String.t()}]
  def available do
    for provider <- LLMDB.providers(),
        configured?(provider.id),
        {_provider, id} <-
          LLMDB.candidates(require: [chat: true, tools: true], scope: provider.id),
        {:ok, model} <- [LLMDB.model(provider.id, id)] do
      %{spec: "#{provider.id}:#{id}", name: model.name || id}
    end
  end

  defp configured?(provider),
    do: match?({:ok, creds} when map_size(creds) > 0, Sycophant.Credentials.resolve(provider))
end
