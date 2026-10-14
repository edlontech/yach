defmodule Yach.Auth.Store do
  @moduledoc """
  Owner-only JSON storage for OAuth identity and credentials.

  Callers must hold the provider's lease for every write. Records and decode
  errors are never logged; invalid file contents produce only a fixed reason.
  """

  alias Sycophant.OAuth.Credential
  alias Sycophant.Serializable
  alias Sycophant.Serializable.Decoder

  @type t :: %{
          host_id: String.t(),
          client_id: String.t() | nil,
          email: String.t() | nil,
          id_token: String.t() | nil,
          credential: Credential.t() | nil
        }

  @doc "Returns the provider's credential file path."
  @spec path(String.t()) :: Path.t()
  def path(name) do
    dir = Application.get_env(:yach, :auth_dir, Path.expand("~/.yach/auth"))
    Path.join(dir, name <> ".json")
  end

  @doc "Reads a record, returning nil when no credential file exists."
  @spec read(String.t()) :: {:ok, t() | nil} | {:error, term()}
  def read(name) do
    case File.read(path(name)) do
      {:ok, contents} -> decode(contents)
      {:error, :enoent} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Atomically writes an owner-only record while the caller holds the provider lease."
  @spec write(String.t(), t()) :: :ok | {:error, term()}
  def write(name, record) do
    target = path(name)
    dir = Path.dirname(target)

    temp =
      target <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false) <> ".tmp"

    data = Map.put(record, :credential, encode_credential(record.credential))
    contents = JSON.encode!(Map.put(data, :version, 1))

    with :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(dir, 0o700),
         {:ok, file} <- File.open(temp, [:write, :binary, :exclusive]) do
      try do
        with :ok <- File.chmod(temp, 0o600),
             :ok <- IO.binwrite(file, contents),
             :ok <- :file.sync(file),
             :ok <- File.close(file) do
          File.rename(temp, target)
        end
      after
        File.close(file)
        File.rm(temp)
      end
    end
  end

  defp encode_credential(nil), do: nil
  defp encode_credential(%Credential{} = credential), do: Serializable.to_map(credential)

  defp decode_credential(nil), do: nil

  defp decode_credential(%{"__type__" => "OAuthCredential"} = data),
    do: Decoder.from_map(data)

  defp decode(contents) do
    case JSON.decode(contents) do
      {:ok, data} -> decode_record(data)
      {:error, _reason} -> {:error, :invalid_json}
    end
  end

  defp decode_record(%{"version" => 1, "host_id" => host_id} = data) when is_binary(host_id) do
    identity = [data["client_id"], data["email"], data["id_token"]]

    if Enum.all?(identity, &(is_nil(&1) or is_binary(&1))) do
      {:ok,
       %{
         host_id: host_id,
         client_id: data["client_id"],
         email: data["email"],
         id_token: data["id_token"],
         credential: decode_credential(data["credential"])
       }}
    else
      {:error, :invalid_record}
    end
  rescue
    _ -> {:error, :invalid_record}
  end

  defp decode_record(_), do: {:error, :invalid_record}
end
