defmodule Yach.Auth.ApiKey do
  @moduledoc """
  Provider API keys kept in the OS keychain (`HushOsKeychain`), with the
  provider's environment variable as the fallback.

  Stored keys are copied into `config :sycophant, :providers`, which
  `Sycophant.Credentials` reads before environment variables, so a stored key
  wins and an absent one falls back to the env var. `load/0` does this once at
  boot; `put/2` and `delete/1` keep the keychain and the config in step.

  Keys never reach logs: errors carry only the OS store and service name.
  """

  require Logger

  @type provider :: %{
          id: atom(),
          name: String.t(),
          env: String.t(),
          source: :keychain | :env | nil
        }

  @doc """
  LLMDB providers that authenticate with a single API key and have
  tool-capable chat models, sorted by name. `source` tells where the key in
  use comes from.
  """
  @spec providers() :: [provider()]
  def providers do
    for provider <- api_key_providers() do
      %{
        id: provider.id,
        name: display_name(provider),
        env: hd(provider.env),
        source: source(provider)
      }
    end
    |> Enum.sort_by(&String.downcase(&1.name))
  end

  @doc "Copies every key stored in the keychain into Sycophant's provider config."
  @spec load() :: :ok
  def load do
    api_key_providers()
    |> Task.async_stream(&{&1.id, HushOsKeychain.fetch(service(&1.id))},
      ordered: false,
      timeout: :infinity
    )
    |> Enum.each(fn
      {:ok, {id, {:ok, key}}} -> put_config(id, key)
      {:ok, {_id, {:error, :not_found}}} -> :ok
      {:ok, {_id, {:error, {:unavailable, _message}}}} -> :ok
      {:ok, {id, {:error, reason}}} -> Logger.warning(format_error(reason, id))
    end)
  end

  @doc "Stores `key` in the keychain and starts using it right away."
  @spec put(atom(), String.t()) :: :ok | {:error, String.t()}
  def put(provider, key) do
    case HushOsKeychain.put(service(provider), key) do
      :ok -> put_config(provider, key)
      {:error, reason} -> {:error, format_error(reason, provider)}
    end
  end

  @doc "Deletes the stored key, falling back to the env var from now on."
  @spec delete(atom()) :: :ok | {:error, String.t()}
  def delete(provider) do
    case HushOsKeychain.delete(service(provider)) do
      ok when ok in [:ok, {:error, :not_found}] ->
        update_config(provider, &Keyword.delete(&1, :api_key))

      {:error, reason} ->
        {:error, format_error(reason, provider)}
    end
  end

  @doc "The keychain service name a provider's key is stored under."
  @spec service(atom()) :: String.t()
  def service(provider), do: "yach.api_key.#{provider}"

  @doc "Returns the key Yach uses for `provider`: the stored one, else its env var."
  @spec fetch(atom()) :: {:ok, String.t()} | {:error, :not_found}
  def fetch(provider) do
    case Sycophant.Credentials.resolve(provider) do
      {:ok, %{api_key: key}} when is_binary(key) and key != "" -> {:ok, key}
      _missing -> {:error, :not_found}
    end
  end

  defp api_key_providers do
    for provider <- LLMDB.providers(),
        api_key_env?(provider.env),
        LLMDB.candidates(require: [chat: true, tools: true], scope: provider.id) != [],
        do: provider
  end

  # Mirrors how Sycophant.Credentials names env credentials, so a stored key
  # lands under the same `:api_key` the env var would.
  defp api_key_env?([_ | _] = env),
    do:
      Enum.all?(env, &(&1 |> String.downcase() |> String.replace(~r/^[a-z]+_/, "") == "api_key"))

  defp api_key_env?(_env), do: false

  defp source(provider) do
    cond do
      stored?(provider.id) -> :keychain
      Enum.any?(provider.env, &System.get_env/1) -> :env
      true -> nil
    end
  end

  defp stored?(id),
    do: is_binary(get_in(Application.get_env(:sycophant, :providers, []), [id, :api_key]))

  defp display_name(%{name: name}) when is_binary(name) and name != "", do: name
  defp display_name(%{id: id}), do: to_string(id)

  defp put_config(provider, key), do: update_config(provider, &Keyword.put(&1, :api_key, key))

  defp update_config(provider, fun) do
    providers = Application.get_env(:sycophant, :providers, [])

    Application.put_env(
      :sycophant,
      :providers,
      Keyword.update(providers, provider, fun.([]), fun)
    )
  end

  defp format_error(reason, provider), do: HushOsKeychain.format_error(reason, service(provider))
end
