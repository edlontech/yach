defmodule Yach.MCP.OAuth do
  @moduledoc """
  The in-VM owner of MCP OAuth state, keyed by resource: the canonical URL of
  an HTTP MCP server.

  Tokens live only in the OS keychain (`Yach.MCP.OAuth.Store`) and are read on
  every `access_token/2` call, so a sign-in, sign-out or refresh by another VM
  is seen at once. `access_token/2` runs in the caller, not in this process, so
  a slow refresh for one server never blocks another; refreshes of one
  resource are serialized across processes and VMs by a `Yach.Auth.Lease`
  and re-read the record under it, so a rotated refresh token is never used
  twice.

  This process only holds the last authorization challenge per resource (for
  scope step-up) and a cache of which resources are signed in, so listing
  servers does not read the keychain each time. Neither holds a token.
  """
  use GenServer

  alias Yach.Auth.Lease
  alias Yach.MCP.Config
  alias Yach.MCP.OAuth.Flow
  alias Yach.MCP.OAuth.Store

  @expiry_margin 60

  @type target :: %{
          id: String.t(),
          resource: String.t(),
          client_id: String.t() | nil,
          client_secret: String.t() | nil
        }
  @type outcome ::
          {:signed_in, String.t()} | {:login_failed, :cancelled | :timeout | String.t()}

  @doc "Starts the owner registered under this module's name."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  The canonical resource of an http declaration: lowercase scheme and host,
  no default port, no fragment. `:none` for stdio servers and for declarations
  that send their own `authorization` header.
  """
  @spec resource_of(Config.declaration()) :: {:ok, String.t()} | :none | {:error, String.t()}
  def resource_of(%{transport: {:http, %{url: url, headers: headers}}}) do
    if Enum.any?(Map.keys(headers), &(String.downcase(&1) == "authorization")),
      do: :none,
      else: with({:ok, url} <- Config.resolve(url), do: canonical(url))
  end

  def resource_of(_declaration), do: :none

  defp canonical(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} = uri
      when scheme in ["http", "https"] and host not in [nil, ""] ->
        port = if uri.port == URI.default_port(scheme), do: nil, else: uri.port
        {:ok, URI.to_string(%URI{uri | host: String.downcase(host), port: port, fragment: nil})}

      _other ->
        {:error, "invalid MCP server URL"}
    end
  end

  @doc """
  A usable access token for `resource` with its fingerprint (the first 16
  bytes of its SHA-256, never the token), refreshing under the resource's
  lease when it expires within a minute or its fingerprint equals `reject:`.
  A refresh the server refuses, or a missing refresh token, deletes the record
  and is `:signed_out`; a transient failure keeps it.
  """
  @spec access_token(String.t(), keyword()) ::
          {:ok, String.t(), binary()} | :signed_out | {:error, String.t()}
  def access_token(resource, opts \\ []) do
    reject = Keyword.get(opts, :reject)

    case read(resource) do
      {:ok, record} ->
        if usable?(record, reject), do: ok(record), else: refresh_under_lease(resource, reject)

      other ->
        other
    end
  end

  @doc "Whether a record is stored for `resource`, from a cache filled on first ask."
  @spec signed_in?(String.t()) :: boolean()
  def signed_in?(resource) do
    GenServer.call(__MODULE__, {:signed_in?, resource})
  catch
    :exit, _reason -> false
  end

  @doc "Remembers the last authorization challenge for `resource`."
  @spec challenged(String.t(), Anubis.Client.Authorization.Challenge.t()) :: :ok
  def challenged(resource, challenge),
    do: GenServer.cast(__MODULE__, {:challenged, resource, challenge})

  @doc "The last authorization challenge for `resource`, or nil."
  @spec challenge(String.t()) :: Anubis.Client.Authorization.Challenge.t() | nil
  def challenge(resource) do
    GenServer.call(__MODULE__, {:challenge, resource})
  catch
    :exit, _reason -> nil
  end

  defp refresh_under_lease(resource, reject) do
    ("mcp_oauth:" <> Store.service(resource))
    |> Lease.with_lease(
      fn ->
        case read(resource) do
          {:ok, record} -> if usable?(record, reject), do: ok(record), else: refresh(record)
          other -> other
        end
      end,
      ttl: 30_000
    )
    |> case do
      {:error, :lease_timeout} -> {:error, "timed out waiting for a token refresh"}
      result -> result
    end
  end

  defp refresh(%{refresh_token: nil} = record), do: drop(record)

  defp refresh(record) do
    case Flow.refresh(record) do
      {:ok, fresh} -> with :ok <- Store.put(fresh), do: ok(fresh)
      {:error, :rejected} -> drop(record)
      {:error, message} -> {:error, message}
    end
  end

  defp drop(record) do
    with :ok <- Store.delete(record.resource) do
      known(record.resource, false)
      :signed_out
    end
  end

  defp read(resource) do
    case Store.fetch(resource) do
      {:ok, record} ->
        {:ok, record}

      :not_found ->
        known(resource, false)
        :signed_out

      {:error, {:unavailable, _message}} ->
        :signed_out

      {:error, message} ->
        {:error, message}
    end
  end

  defp ok(record) do
    known(record.resource, true)
    {:ok, record.access_token, fingerprint(record.access_token)}
  end

  defp usable?(record, reject) do
    fingerprint(record.access_token) != reject and
      (is_nil(record.expires_at) or
         DateTime.diff(record.expires_at, DateTime.utc_now()) > @expiry_margin)
  end

  defp fingerprint(token), do: binary_part(:crypto.hash(:sha256, token), 0, 16)

  defp known(resource, signed_in?), do: GenServer.cast(__MODULE__, {:known, resource, signed_in?})

  @impl true
  def init(_opts), do: {:ok, %{known: %{}, challenges: %{}}}

  @impl true
  def handle_call({:signed_in?, resource}, _from, state) do
    case Map.fetch(state.known, resource) do
      {:ok, signed_in?} ->
        {:reply, signed_in?, state}

      :error ->
        signed_in? = match?({:ok, _record}, Store.fetch(resource))
        {:reply, signed_in?, put_in(state.known[resource], signed_in?)}
    end
  end

  def handle_call({:challenge, resource}, _from, state),
    do: {:reply, Map.get(state.challenges, resource), state}

  @impl true
  def handle_cast({:known, resource, signed_in?}, state),
    do: {:noreply, put_in(state.known[resource], signed_in?)}

  def handle_cast({:challenged, resource, challenge}, state),
    do: {:noreply, put_in(state.challenges[resource], challenge)}

  @impl true
  def format_status(%{state: state} = status),
    do: %{status | state: %{state | challenges: :redacted}}
end
