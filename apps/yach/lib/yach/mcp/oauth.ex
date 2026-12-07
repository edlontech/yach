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
  scope step-up), a cache of which resources are signed in, so listing
  servers does not read the keychain each time, and the pending sign-ins.
  None of them holds a token.

  A sign-in (`start_login/2`) runs discovery and client registration in the
  caller, then hands its loopback listener (`Yach.Auth.Callback`) to this
  process, which races the callback against a pasted redirect URL
  (`complete_login/2`) for up to ten minutes. The code exchange and the
  keychain write run in a `Yach.Auth.Tasks` child; on success every server
  using the resource is restarted (`Catalog.restart_resource/1`). The
  outcome goes to the caller's notify function in its own process, so a
  failing notification never takes this process down.
  """
  use GenServer

  alias Yach.Auth.Callback
  alias Yach.Auth.Lease
  alias Yach.MCP.Catalog
  alias Yach.MCP.Config
  alias Yach.MCP.OAuth.Flow
  alias Yach.MCP.OAuth.Store

  @expiry_margin 60

  @type target :: %{
          required(:id) => String.t(),
          required(:resource) => String.t(),
          required(:client_id) => String.t() | nil,
          required(:client_secret) => String.t() | nil,
          optional(:metadata) => Flow.metadata()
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

  @doc """
  The canonical form of an http(s) URL: lowercase scheme and host, no default
  port, no fragment.
  """
  @spec canonical(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def canonical(url) do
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
    resource
    |> lease()
    |> Lease.with_lease(fn -> leased_refresh(resource, reject) end, ttl: 30_000)
    |> case do
      {:error, :lease_timeout} -> {:error, "timed out waiting for a token refresh"}
      result -> result
    end
  end

  defp leased_refresh(resource, reject) do
    case read(resource) do
      {:ok, record} -> if usable?(record, reject), do: ok(record), else: refresh(record)
      other -> other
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

  @doc """
  Starts a sign-in for `target` and returns the authorization URL to open.

  Discovery (skipped when the target carries ready `metadata`, as A2A
  agents do), client registration (unless the target has a `client_id`) and
  the URL run in the caller; the loopback listener is then handed to this
  process, which waits for the callback or `complete_login/2`. A sign-in
  already pending for the resource is replaced and told `:cancelled`. The
  outcome is passed to `notify` in a separate process.
  """
  @spec start_login(target(), (outcome() -> any())) :: {:ok, String.t()} | {:error, String.t()}
  def start_login(target, notify) when is_function(notify, 1) do
    challenge = challenge(target.resource)

    case Callback.listen(port: 0) do
      {:ok, socket, redirect_uri} ->
        with {:ok, metadata} <- metadata(target, challenge),
             {:ok, client} <- login_client(target, metadata, redirect_uri),
             {:ok, url, session} <-
               Flow.authorize_url(metadata, client, redirect_uri, scope(challenge, metadata)),
             :ok <- hand_over(socket) do
          login = %{target: target, notify: notify, metadata: metadata, client: client}
          GenServer.call(__MODULE__, {:login, socket, Map.put(login, :session, session)})
          {:ok, url}
        else
          {:error, message} ->
            :gen_tcp.close(socket)
            {:error, message}
        end

      {:error, _reason} ->
        {:error, "could not open the sign-in callback listener"}
    end
  catch
    :exit, _reason -> {:error, "MCP sign-in is unavailable"}
  end

  @doc """
  Completes the pending sign-in for `resource` with a pasted redirect URL. Only
  a `/auth/callback` URL carrying the pending `state` is accepted; anything
  else leaves the sign-in waiting.
  """
  @spec complete_login(String.t(), String.t()) :: :ok | {:error, :no_pending_login | :invalid_url}
  def complete_login(resource, url) when is_binary(url) do
    GenServer.call(__MODULE__, {:complete_login, resource, url})
  catch
    :exit, _reason -> {:error, :no_pending_login}
  end

  @doc "Cancels the pending sign-in for `resource`, if any, telling it `:cancelled`."
  @spec cancel_login(String.t()) :: :ok
  def cancel_login(resource) do
    GenServer.call(__MODULE__, {:cancel_login, resource})
  catch
    :exit, _reason -> :ok
  end

  @doc """
  Signs out of `resource`: cancels a pending sign-in, deletes the stored record
  under the resource's lease and restarts the servers using it.
  """
  @spec logout(String.t()) :: :ok | {:error, String.t()}
  def logout(resource) do
    :ok = cancel_login(resource)

    case Lease.with_lease(lease(resource), fn -> Store.delete(resource) end, ttl: 30_000) do
      :ok ->
        known(resource, false)
        Catalog.restart_resource(resource)

      {:error, :lease_timeout} ->
        {:error, "timed out waiting for a token refresh"}

      {:error, message} ->
        {:error, message}
    end
  end

  # Ready metadata must be for the target's own endpoint: its `mcp_url` keys
  # the stored tokens.
  defp metadata(%{metadata: %{mcp_url: url} = metadata, resource: url}, _challenge),
    do: {:ok, metadata}

  defp metadata(%{metadata: _other}, _challenge),
    do: {:error, "sign-in metadata is for another endpoint"}

  defp metadata(target, challenge), do: Flow.discover(target.resource, challenge)

  defp login_client(%{client_id: nil}, metadata, redirect_uri),
    do: Flow.register(metadata, redirect_uri)

  defp login_client(target, _metadata, _redirect_uri) do
    method = if target.client_secret, do: :client_secret_post

    {:ok,
     %{client_id: target.client_id, client_secret: target.client_secret, auth_method: method}}
  end

  defp scope(%{scope: scope}, _metadata) when is_binary(scope) and scope != "", do: scope
  defp scope(_challenge, %{scopes_supported: [_ | _] = scopes}), do: Enum.join(scopes, " ")
  defp scope(_challenge, _metadata), do: nil

  defp hand_over(socket) do
    case :gen_tcp.controlling_process(socket, Process.whereis(__MODULE__)) do
      :ok -> :ok
      {:error, _reason} -> {:error, "MCP sign-in is unavailable"}
    end
  end

  defp lease(resource), do: "mcp_oauth:" <> Store.service(resource)

  @impl true
  def init(opts) do
    {:ok,
     %{
       known: %{},
       challenges: %{},
       logins: %{},
       login_timeout: Keyword.get(opts, :login_timeout, :timer.minutes(10))
     }}
  end

  @impl true
  def handle_call({:login, socket, login}, _from, state) do
    resource = login.target.resource
    state = end_login(state, resource, {:login_failed, :cancelled})

    login =
      Map.merge(login, %{
        socket: socket,
        acceptor: Callback.accept(socket, self()),
        timer: :erlang.start_timer(state.login_timeout, self(), {:login_timeout, resource})
      })

    {:reply, :ok, put_in(state.logins[resource], login)}
  end

  def handle_call({:complete_login, resource, url}, _from, state) do
    case Map.fetch(state.logins, resource) do
      {:ok, %{session: session}} ->
        with %URI{path: "/auth/callback", query: query} when is_binary(query) <- URI.parse(url),
             params = URI.decode_query(query),
             true <- state_matches?(params, session) do
          {:reply, :ok, exchange(state, resource, params)}
        else
          _invalid -> {:reply, {:error, :invalid_url}, state}
        end

      _none_or_exchanging ->
        {:reply, {:error, :no_pending_login}, state}
    end
  end

  def handle_call({:cancel_login, resource}, _from, state),
    do: {:reply, :ok, end_login(state, resource, {:login_failed, :cancelled})}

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
  def handle_info({:callback, params}, state) do
    logins = Map.new(state.logins, fn {r, login} -> {r, Map.put(login, :rearm, true)} end)
    state = %{state | logins: logins}

    case Enum.find(logins, fn {_r, login} -> state_matches?(params, login[:session]) end) do
      {resource, _login} -> {:noreply, exchange(state, resource, params)}
      nil -> {:noreply, state}
    end
  end

  def handle_info({ref, result}, state) when is_reference(ref) do
    case Enum.find(state.logins, fn {_r, login} -> match?(%Task{ref: ^ref}, login[:task]) end) do
      {resource, login} ->
        Process.demonitor(ref, [:flush])
        {:noreply, finish(state, resource, login, result)}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Enum.find(state.logins, fn {_r, login} -> down?(login, ref) end) do
      {resource, %{task: %Task{}}} ->
        {:noreply, end_login(state, resource, {:login_failed, "sign-in failed"})}

      {resource, %{rearm: true, socket: socket} = login} ->
        login = %{login | acceptor: Callback.accept(socket, self()), rearm: false}
        {:noreply, put_in(state.logins[resource], login)}

      _other ->
        {:noreply, state}
    end
  end

  def handle_info({:timeout, timer, {:login_timeout, resource}}, state) do
    case state.logins[resource] do
      %{timer: ^timer} -> {:noreply, end_login(state, resource, {:login_failed, :timeout})}
      _other -> {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def format_status(%{state: state} = status) do
    %{status | state: %{state | challenges: :redacted, logins: :redacted}}
    |> Map.replace(:message, :redacted)
  end

  defp state_matches?(%{"state" => given}, %{state: expected})
       when is_binary(given) and byte_size(given) == byte_size(expected),
       do: :crypto.hash_equals(given, expected)

  defp state_matches?(_params, _session), do: false

  defp exchange(state, resource, params) do
    login = close_listener(state.logins[resource])
    %{metadata: metadata, client: client, session: session} = login

    task =
      Task.Supervisor.async_nolink(Yach.Auth.Tasks, fn ->
        with {:ok, record} <- Flow.exchange(metadata, client, session, params),
             do: store(record)
      end)

    put_in(state.logins[resource], login |> Map.delete(:session) |> Map.put(:task, task))
  end

  defp store(record) do
    case Lease.with_lease(lease(record.resource), fn -> Store.put(record) end, ttl: 30_000) do
      {:error, :lease_timeout} -> {:error, "timed out waiting for a token refresh"}
      result -> result
    end
  end

  defp finish(state, resource, login, :ok) do
    Catalog.restart_resource(resource)

    state = %{
      state
      | known: Map.put(state.known, resource, true),
        challenges: Map.delete(state.challenges, resource)
    }

    end_login(state, resource, {:signed_in, login.target.id})
  end

  defp finish(state, resource, _login, {:error, :cancelled}),
    do: end_login(state, resource, {:login_failed, :cancelled})

  defp finish(state, resource, _login, {:error, message}),
    do: end_login(state, resource, {:login_failed, message})

  defp end_login(state, resource, outcome) do
    case Map.pop(state.logins, resource) do
      {nil, _logins} ->
        state

      {login, logins} ->
        login = close_listener(login)
        if task = login[:task], do: Task.shutdown(task, :brutal_kill)
        notify = login.notify
        Task.Supervisor.start_child(Yach.Auth.Tasks, fn -> notify.(outcome) end)
        %{state | logins: logins}
    end
  end

  defp down?(%{task: %Task{ref: ref}}, ref), do: true
  defp down?(%{acceptor: {_pid, ref}}, ref), do: true
  defp down?(_login, _ref), do: false

  defp close_listener(%{socket: socket, acceptor: {acceptor, ref}, timer: timer} = login) do
    :erlang.cancel_timer(timer)
    Process.unlink(acceptor)
    Process.demonitor(ref, [:flush])
    Process.exit(acceptor, :kill)
    :gen_tcp.close(socket)
    Map.drop(login, [:socket, :acceptor, :timer])
  end

  defp close_listener(login), do: login
end
