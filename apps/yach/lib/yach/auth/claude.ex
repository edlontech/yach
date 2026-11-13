defmodule Yach.Auth.Claude do
  @moduledoc """
  Signs in to a Claude Pro/Max plan and hands out its access token.

  Works like `Yach.Auth.ChatGPT`. The credential file is the source of truth
  and is read on every request, so a login, logout or refresh by another VM
  is seen at once. `access_token/0` runs in the caller and refreshes under
  `Yach.Auth.Lease`. A login races the loopback callback on
  `http://localhost:<port>/callback` against a pasted redirect URL; the first
  one carrying the pending `state` wins and the exchange runs in a
  `Yach.Auth.Tasks` child. Only the pending login is held in process state.

  `Yach.Auth.Claude.Request` shapes the requests these tokens are used for.
  """
  use GenServer

  require Logger

  alias Sycophant.Error.Invalid.OAuthFailed
  alias Sycophant.OAuth.Credential
  alias Yach.Auth.Callback
  alias Yach.Auth.Claude.OAuth
  alias Yach.Auth.Lease
  alias Yach.Auth.Store
  alias Yach.Error.Provider.Claude, as: ClaudeError

  @name "anthropic_claude"
  @path "/callback"

  @doc "Starts the token owner registered under this module's name."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Returns a valid access token, refreshing under the lease when it is about to expire."
  @spec access_token() :: {:ok, String.t()} | {:error, ClaudeError.t()}
  def access_token, do: token(read(), &refresh_under_lease/1)

  @doc "Reports the sign-in state from the credential file."
  @spec status() ::
          :signed_out | {:signed_in, %{email: String.t() | nil, expires_at: DateTime.t()}}
  def status do
    case read() do
      %{credential: %Credential{} = credential} = record ->
        {:signed_in, %{email: record.email, expires_at: credential.expires_at}}

      _signed_out ->
        :signed_out
    end
  end

  @doc """
  Looks up the plan behind the sign-in: organization type, rate-limit tier,
  subscription status and whether extra usage is on.
  """
  @spec profile() :: {:ok, OAuth.profile()} | {:error, ClaudeError.t() | String.t()}
  def profile do
    with {:ok, token} <- access_token(), do: OAuth.profile(token)
  end

  @doc """
  Drops the credential. Returns `{:error, :sign_out_failed}` when the lease
  times out or the write fails; the credential is then kept.
  """
  @spec logout() :: :ok | {:error, :sign_out_failed}
  def logout do
    case Lease.with_lease(@name, fn -> sign_out(read()) end, []) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("could not sign out of Claude at #{Store.path(@name)}: #{inspect(reason)}")
        {:error, :sign_out_failed}
    end
  end

  @doc """
  Starts a sign-in and returns the authorization URL to open.

  Replaces any login in progress, whose subscriber receives
  `{:login_failed, :cancelled}`. The outcome is sent to `subscriber` as
  `{Yach.Auth.Claude, outcome}`, where a success is
  `{:signed_in, %{email: email, profile: profile_or_nil}}`.
  """
  @spec start_login(pid()) :: {:ok, String.t()} | {:error, term()}
  def start_login(subscriber) when is_pid(subscriber) do
    GenServer.call(__MODULE__, {:start_login, subscriber}, 60_000)
  catch
    :exit, _reason -> {:error, :login_unavailable}
  end

  @doc """
  Completes the pending login with a pasted redirect URL.

  Accepts only a URL with path `/callback`, a query, and the pending login's
  `state`; anything else returns `{:error, :invalid_url}` and the login keeps
  waiting.
  """
  @spec complete_login(String.t()) :: :ok | {:error, :no_pending_login | :invalid_url}
  def complete_login(url) when is_binary(url) do
    GenServer.call(__MODULE__, {:complete_login, url}, 60_000)
  catch
    :exit, _reason -> {:error, :no_pending_login}
  end

  @doc "Cancels the login in progress, if any; its subscriber receives `{:login_failed, :cancelled}`."
  @spec cancel_login() :: :ok
  def cancel_login do
    GenServer.call(__MODULE__, :cancel_login, 60_000)
  catch
    :exit, _reason -> :ok
  end

  @impl true
  def init(opts) do
    {:ok,
     %{
       login_timeout: Keyword.get(opts, :login_timeout, :timer.minutes(10)),
       port: Keyword.get(opts, :port, 53_692)
     }}
  end

  @impl true
  def handle_call({:start_login, subscriber}, _from, state) do
    state = end_login(state, {:login_failed, :cancelled})

    case Callback.listen(port: state.port, path: @path, host: "localhost") do
      {:ok, socket, redirect_uri} ->
        {url, session} = OAuth.authorize_url(redirect_uri)

        pending = %{
          session: session,
          socket: socket,
          acceptor: Callback.accept(socket, self(), @path),
          timer: :erlang.start_timer(state.login_timeout, self(), :login_timeout),
          subscriber: subscriber
        }

        {:reply, {:ok, url}, Map.merge(state, pending)}

      error ->
        {:reply, error, state}
    end
  end

  def handle_call({:complete_login, url}, _from, %{session: session} = state) do
    with %URI{path: @path, query: query} when is_binary(query) <- URI.parse(url),
         params = URI.decode_query(query),
         true <- state_matches?(params, session) do
      {:reply, :ok, exchange(state, params)}
    else
      _invalid -> {:reply, {:error, :invalid_url}, state}
    end
  end

  def handle_call({:complete_login, _url}, _from, state),
    do: {:reply, {:error, :no_pending_login}, state}

  def handle_call(:cancel_login, _from, state),
    do: {:reply, :ok, end_login(state, {:login_failed, :cancelled})}

  @impl true
  def handle_info({:callback, params}, %{session: session} = state) do
    if state_matches?(params, session) do
      {:noreply, exchange(state, params)}
    else
      {:noreply, %{state | acceptor: Callback.accept(state.socket, self(), @path)}}
    end
  end

  def handle_info({:callback, _params}, state), do: {:noreply, state}

  def handle_info({ref, result}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, end_login(state, login_outcome(result))}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{task: %Task{ref: ref}} = state) do
    {:noreply, end_login(state, {:login_failed, %RuntimeError{message: "sign-in failed"}})}
  end

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state), do: {:noreply, state}

  def handle_info({:timeout, timer, :login_timeout}, %{timer: timer} = state),
    do: {:noreply, end_login(state, {:login_failed, :timeout})}

  def handle_info({:timeout, _timer, :login_timeout}, state), do: {:noreply, state}

  @impl true
  def format_status(%{state: %{session: _session} = state} = status),
    do: %{status | state: %{state | session: :redacted}}

  def format_status(status), do: status

  defp state_matches?(%{"state" => given}, %{state: expected})
       when is_binary(given) and byte_size(given) == byte_size(expected),
       do: :crypto.hash_equals(given, expected)

  defp state_matches?(_params, _session), do: false

  defp exchange(%{session: session} = state, params) do
    state = close_listener(state)

    task =
      Task.Supervisor.async_nolink(Yach.Auth.Tasks, fn ->
        with {:ok, credential} <- OAuth.exchange(session, params) do
          {:ok, credential, signed_in_profile(credential)}
        end
      end)

    Map.merge(Map.take(state, [:login_timeout, :port, :subscriber]), %{task: task})
  end

  defp signed_in_profile(credential) do
    case OAuth.profile(credential.access_token) do
      {:ok, profile} -> profile
      {:error, _reason} -> nil
    end
  end

  defp login_outcome({:ok, credential, profile}) do
    email = credential.email || (profile && profile.email)

    write = fn ->
      record = %{host_id: host_id(read()), client_id: credential.client_id, email: email}
      Store.write(@name, Map.merge(record, %{id_token: nil, credential: credential}))
    end

    case Lease.with_lease(@name, write, []) do
      :ok ->
        {:signed_in, %{email: email, profile: profile}}

      {:error, reason} ->
        message = "could not save Claude sign-in to #{Store.path(@name)}: #{inspect(reason)}"
        {:login_failed, %RuntimeError{message: message}}
    end
  end

  defp login_outcome({:error, error}), do: {:login_failed, error}

  # `Yach.Auth.Store` records carry an installation id; Anthropic never sees it.
  defp host_id(%{host_id: host_id}), do: host_id
  defp host_id(nil), do: "urn:uuid:" <> Ecto.UUID.generate()

  defp end_login(state, outcome) do
    state = close_listener(state)
    if task = state[:task], do: Task.shutdown(task, :brutal_kill)
    if subscriber = state[:subscriber], do: send(subscriber, {__MODULE__, outcome})
    Map.take(state, [:login_timeout, :port])
  end

  defp close_listener(%{socket: socket, acceptor: {acceptor, ref}, timer: timer} = state) do
    :erlang.cancel_timer(timer)
    Process.unlink(acceptor)
    Process.demonitor(ref, [:flush])
    Process.exit(acceptor, :kill)
    :gen_tcp.close(socket)
    Map.drop(state, [:session, :socket, :acceptor, :timer])
  end

  defp close_listener(state), do: state

  defp sign_out(%{credential: %Credential{}} = record),
    do: Store.write(@name, %{record | credential: nil})

  defp sign_out(_record), do: :ok

  defp token(%{credential: %Credential{} = credential} = record, on_expired) do
    if Credential.expired?(credential),
      do: on_expired.(record),
      else: {:ok, credential.access_token}
  end

  defp token(_record, _on_expired), do: error(:signed_out)

  defp refresh_under_lease(_record) do
    case Lease.with_lease(@name, fn -> token(read(), &refresh/1) end, []) do
      {:error, :lease_timeout} -> error(:refresh_failed)
      result -> result
    end
  end

  defp refresh(record) do
    case OAuth.refresh(record.credential) do
      {:ok, credential} ->
        with :ok <- write(%{record | credential: credential}), do: {:ok, credential.access_token}

      {:error, %OAuthFailed{code: "invalid_grant"}} ->
        with :ok <- write(%{record | credential: nil}), do: error(:relogin)

      {:error, _reason} ->
        error(:refresh_failed)
    end
  end

  defp write(record) do
    case Store.write(@name, record) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("could not write #{Store.path(@name)}: #{inspect(reason)}")
        error(:refresh_failed)
    end
  end

  defp read do
    case Store.read(@name) do
      {:ok, record} ->
        record

      {:error, reason} ->
        Logger.warning("ignoring unreadable #{Store.path(@name)}: #{inspect(reason)}")
        nil
    end
  end

  defp error(reason), do: {:error, %ClaudeError{reason: reason}}
end
