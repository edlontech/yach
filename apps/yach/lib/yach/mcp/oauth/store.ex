defmodule Yach.MCP.OAuth.Store do
  @moduledoc """
  MCP OAuth credentials kept in the OS keychain (`HushOsKeychain`), one item
  per resource (the canonical MCP server URL).

  Each item is versioned JSON holding the OAuth client and its tokens, and the
  resource indicator the tokens were issued for (nil for A2A agents). Records
  never reach logs: errors carry only the OS store and the service name, and
  unreadable contents produce a fixed reason.
  """

  @type t :: %{
          required(:resource) => String.t(),
          required(:issuer) => String.t(),
          required(:token_endpoint) => String.t(),
          required(:client_id) => String.t(),
          required(:client_secret) => String.t() | nil,
          required(:auth_method) => nil | :client_secret_post | :client_secret_basic,
          required(:access_token) => String.t(),
          required(:refresh_token) => String.t() | nil,
          required(:expires_at) => DateTime.t() | nil,
          required(:scope) => String.t() | nil,
          optional(:resource_indicator) => String.t() | nil
        }

  @invalid "invalid stored OAuth record"
  @required ~w(resource issuer token_endpoint client_id access_token)
  @optional ~w(client_secret refresh_token scope)
  @auth_methods %{
    "client_secret_post" => :client_secret_post,
    "client_secret_basic" => :client_secret_basic
  }

  @doc "Reads the record stored for `resource`."
  @spec fetch(String.t()) ::
          {:ok, t()}
          | :not_found
          | {:error, {:unavailable, String.t()}}
          | {:error, String.t()}
  def fetch(resource) do
    service = service(resource)

    case HushOsKeychain.fetch(service) do
      {:ok, contents} -> decode(contents, resource)
      {:error, :not_found} -> :not_found
      {:error, {:unavailable, _message} = unavailable} -> {:error, unavailable}
      {:error, reason} -> {:error, HushOsKeychain.format_error(reason, service)}
    end
  end

  @doc "Stores `record` under its resource, replacing any previous one."
  @spec put(t()) :: :ok | {:error, String.t()}
  def put(record) do
    service = service(record.resource)

    contents =
      record
      |> Map.update!(:expires_at, &(&1 && DateTime.to_iso8601(&1)))
      |> Map.update!(:auth_method, &(&1 && Atom.to_string(&1)))
      |> Map.put(:version, 1)
      |> JSON.encode!()

    case HushOsKeychain.put(service, contents) do
      :ok -> :ok
      {:error, reason} -> {:error, HushOsKeychain.format_error(reason, service)}
    end
  end

  @doc "Deletes the record for `resource`; a missing record is not an error."
  @spec delete(String.t()) :: :ok | {:error, String.t()}
  def delete(resource) do
    service = service(resource)

    case HushOsKeychain.delete(service) do
      ok when ok in [:ok, {:error, :not_found}] -> :ok
      {:error, reason} -> {:error, HushOsKeychain.format_error(reason, service)}
    end
  end

  @doc "The keychain service name for `resource`."
  @spec service(String.t()) :: String.t()
  def service(resource) do
    hash = Base.encode16(:crypto.hash(:sha256, resource), case: :lower)
    "yach.mcp_oauth." <> binary_part(hash, 0, 32)
  end

  defp decode(contents, resource) do
    with {:ok, %{"version" => 1, "resource" => ^resource} = data} <- JSON.decode(contents),
         true <- Enum.all?(@required, &non_empty?(data[&1])),
         true <- Enum.all?(@optional, &(is_nil(data[&1]) or is_binary(data[&1]))),
         {:ok, auth_method} <- auth_method(data["auth_method"]),
         {:ok, expires_at} <- expires_at(data["expires_at"]),
         {:ok, indicator} <- indicator(data) do
      {:ok,
       Map.merge(indicator, %{
         resource: resource,
         issuer: data["issuer"],
         token_endpoint: data["token_endpoint"],
         client_id: data["client_id"],
         client_secret: data["client_secret"],
         auth_method: auth_method,
         access_token: data["access_token"],
         refresh_token: data["refresh_token"],
         expires_at: expires_at,
         scope: data["scope"]
       })}
    else
      _invalid -> {:error, @invalid}
    end
  end

  defp non_empty?(value), do: is_binary(value) and value != ""

  # Kept only when stored: records from before it existed have no key, and
  # `Yach.MCP.OAuth.Flow.refresh/1` then sends their resource.
  defp indicator(%{"resource_indicator" => value}) when is_nil(value) or is_binary(value),
    do: {:ok, %{resource_indicator: value}}

  defp indicator(%{"resource_indicator" => _invalid}), do: :error
  defp indicator(_data), do: {:ok, %{}}

  defp auth_method(nil), do: {:ok, nil}
  defp auth_method(method), do: Map.fetch(@auth_methods, method)

  defp expires_at(nil), do: {:ok, nil}

  defp expires_at(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> {:ok, datetime}
      _error -> :error
    end
  end

  defp expires_at(_value), do: :error
end
