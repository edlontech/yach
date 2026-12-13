defmodule Yach.Auth.ChatGPT do
  @moduledoc """
  Signs in to a ChatGPT plan and hands out its tokens.

  The credential file is the source of truth and is read on every request, so a
  login, logout, or refresh by another VM is seen at once. No credential is ever
  held in process state. `access_token/0` runs in the caller and refreshes
  under `Yach.Auth.Lease`, which serializes refreshes across processes and VMs,
  so a slow refresh never holds up this process.

  A login races the loopback callback against a pasted redirect URL; the first
  one carrying the pending `state` wins and the exchange runs in a
  `Yach.Auth.Tasks` child. Only that pending login and the account's model list
  are held in process state.

  Listing the account's models is a network call to OpenAI, so a successful
  listing is cached here for ten minutes; a login or logout drops it. The
  cache is warmed in the background at start so the model picker opens without
  waiting on the network. `refresh_models/0` skips the cache.

  The host ID in the credential file identifies this installation to OpenAI. A
  Yach home copied to another machine reuses it; delete `~/.yach/auth/` on the
  copy.
  """
  use GenServer

  require Logger

  alias Sycophant.Error.Invalid.OAuthFailed
  alias Sycophant.OAuth.Credential
  alias Sycophant.OAuth.OpenAI
  alias Yach.Auth.Callback
  alias Yach.Auth.Lease
  alias Yach.Auth.Store
  alias Yach.Error.Provider.ChatGPT, as: ChatGPTError

  @name "openai_chatgpt"
  @models_ttl :timer.minutes(10)

  @doc "Starts the token owner registered under this module's name."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Returns a valid access token, refreshing under the lease when it is about to expire."
  @spec access_token() :: {:ok, String.t()} | {:error, ChatGPTError.t()}
  def access_token, do: token(read(), &refresh_under_lease/1)

  @doc "Reports the sign-in state from the credential file."
  @spec status() ::
          :signed_out
          | {:signed_in,
             %{email: String.t() | nil, plan_usage?: boolean(), expires_at: DateTime.t()}}
  def status do
    case read() do
      %{credential: %Credential{} = credential} = record ->
        {:signed_in,
         %{
           email: record.email,
           plan_usage?: OpenAI.plan_usage_enabled?(credential),
           expires_at: credential.expires_at
         }}

      _signed_out ->
        :signed_out
    end
  end

  @doc """
  Lists the account's models, or `[]` with a warning when they cannot be listed.

  A successful listing is cached in this process for ten minutes, so opening
  `/models` does not call OpenAI on every keystroke. An expired listing is
  returned at once and refreshed in the background. Failures are not cached.
  """
  @spec models() :: [%{slug: String.t(), display_name: String.t()}]
  def models do
    case GenServer.call(__MODULE__, :cached_models, 60_000) do
      {:ok, models} ->
        models

      {:stale, models} ->
        Task.Supervisor.start_child(Yach.Auth.Tasks, &refresh_models/0)
        models

      :miss ->
        refresh_models()
    end
  catch
    :exit, _reason -> []
  end

  @doc """
  Lists the account's models from OpenAI, skipping the cache, and caches a
  successful listing. Returns `[]` with a warning when they cannot be listed;
  a failure keeps the cached listing.
  """
  @spec refresh_models() :: [%{slug: String.t(), display_name: String.t()}]
  def refresh_models do
    with {:ok, token} <- access_token(),
         {:ok, models} <- OpenAI.list_models(token) do
      GenServer.cast(__MODULE__, {:cache_models, models})
      models
    else
      {:error, error} ->
        Logger.warning("could not list ChatGPT models: #{Exception.message(error)}")
        []
    end
  end

  @doc """
  Revokes the refresh token (best effort) and drops the credential, keeping the
  registration for re-login. Returns `{:error, :sign_out_failed}` when the lease
  times out, the write fails, or the call exits; the credential is then kept.
  """
  @spec logout() :: :ok | {:error, :sign_out_failed}
  def logout do
    GenServer.call(__MODULE__, :logout, 60_000)
  catch
    :exit, _reason -> {:error, :sign_out_failed}
  end

  @doc """
  Starts a sign-in and returns the authorization URL to open.

  Replaces any login in progress, whose subscriber receives
  `{:login_failed, :cancelled}`. The outcome is sent to `subscriber` as
  `{Yach.Auth.ChatGPT, outcome}`.
  """
  @spec start_login(pid()) :: {:ok, String.t()} | {:error, term()}
  def start_login(subscriber) when is_pid(subscriber) do
    GenServer.call(__MODULE__, {:start_login, subscriber}, 60_000)
  catch
    :exit, _reason -> {:error, :login_unavailable}
  end

  @doc """
  Completes the pending login with a pasted redirect URL.

  Accepts only a URL with path `/auth/callback`, a query, and the pending
  login's `state`; anything else returns `{:error, :invalid_url}` and the login
  keeps waiting.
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
    state = %{
      login_timeout: Keyword.get(opts, :login_timeout, :timer.minutes(10)),
      models: nil
    }

    {:ok, state, {:continue, :prefetch_models}}
  end

  @impl true
  def handle_continue(:prefetch_models, state) do
    if match?({:signed_in, %{plan_usage?: true}}, status()) do
      Task.Supervisor.start_child(Yach.Auth.Tasks, &models/0)
    end

    {:noreply, state}
  end

  @impl true
  def handle_call({:start_login, subscriber}, _from, state) do
    state = end_login(state, {:login_failed, :cancelled})
    record = read()
    host_id = host_id(record)

    with {:ok, socket, redirect_uri} <- Callback.listen(),
         {:ok, url, session} <- authorize(socket, redirect_uri, host_id, record) do
      pending = %{
        session: session,
        socket: socket,
        acceptor: Callback.accept(socket, self()),
        timer: :erlang.start_timer(state.login_timeout, self(), :login_timeout),
        subscriber: subscriber,
        host_id: host_id
      }

      {:reply, {:ok, url}, Map.merge(state, pending)}
    else
      error -> {:reply, error, state}
    end
  end

  def handle_call({:complete_login, url}, _from, %{session: session} = state) do
    with %URI{path: "/auth/callback", query: query} when is_binary(query) <- URI.parse(url),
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

  def handle_call(:cached_models, _from, state), do: {:reply, cached_models(state), state}

  def handle_call(:logout, _from, state) do
    reply =
      case read() do
        %{credential: %Credential{} = credential} ->
          _ = OpenAI.revoke(credential)
          signed_out(Lease.with_lease(@name, fn -> sign_out(read()) end, []))

        _signed_out ->
          :ok
      end

    {:reply, reply, Map.put(state, :models, nil)}
  end

  @impl true
  def handle_cast({:cache_models, models}, state),
    do: {:noreply, Map.put(state, :models, {now(), models})}

  @impl true
  def handle_info({:callback, params}, %{session: session} = state) do
    if state_matches?(params, session) do
      {:noreply, exchange(state, params)}
    else
      {:noreply, %{state | acceptor: Callback.accept(state.socket, self())}}
    end
  end

  def handle_info({:callback, _params}, state), do: {:noreply, state}

  def handle_info({ref, result}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, end_login(state, login_outcome(result, state.host_id))}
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

  defp cached_models(%{models: {fetched_at, models}}) do
    if now() - fetched_at < @models_ttl, do: {:ok, models}, else: {:stale, models}
  end

  defp cached_models(_state), do: :miss

  defp now, do: System.monotonic_time(:millisecond)

  defp host_id(%{host_id: host_id}), do: host_id
  defp host_id(nil), do: "urn:uuid:" <> Ecto.UUID.generate()

  defp authorize(socket, redirect_uri, host_id, record) do
    opts = [host_id: host_id, redirect_uri: redirect_uri] ++ login_opts(record)

    case OpenAI.authorize_url(opts) do
      {:ok, _url, _session} = authorized ->
        authorized

      {:error, _error} = error ->
        :gen_tcp.close(socket)
        error
    end
  end

  defp login_opts(%{client_id: client_id} = record) when is_binary(client_id) do
    opts = [client_id: client_id, id_token_hint: record.id_token]
    if record.email, do: opts ++ [login_hint: record.email], else: opts
  end

  defp login_opts(_record), do: [agent_name: "Yach"]

  defp state_matches?(%{"state" => given}, %{state: expected})
       when is_binary(given) and byte_size(given) == byte_size(expected),
       do: :crypto.hash_equals(given, expected)

  defp state_matches?(_params, _session), do: false

  defp exchange(%{session: session} = state, params) do
    state = close_listener(state)

    task =
      Task.Supervisor.async_nolink(Yach.Auth.Tasks, fn -> OpenAI.exchange(session, params) end)

    Map.merge(Map.take(state, [:login_timeout, :subscriber, :host_id]), %{task: task})
  end

  defp login_outcome({:ok, credential}, host_id) do
    record = %{
      host_id: host_id,
      client_id: credential.client_id,
      email: credential.email,
      id_token: credential.id_token,
      credential: credential
    }

    case Lease.with_lease(@name, fn -> Store.write(@name, record) end, []) do
      :ok ->
        {:signed_in,
         %{email: credential.email, plan_usage?: OpenAI.plan_usage_enabled?(credential)}}

      {:error, reason} ->
        message = "could not save ChatGPT sign-in to #{Store.path(@name)}: #{inspect(reason)}"
        {:login_failed, %RuntimeError{message: message}}
    end
  end

  defp login_outcome({:error, error}, _host_id), do: {:login_failed, error}

  defp end_login(state, outcome) do
    state = close_listener(state)
    if task = state[:task], do: Task.shutdown(task, :brutal_kill)
    if subscriber = state[:subscriber], do: send(subscriber, {__MODULE__, outcome})
    Map.take(state, [:login_timeout])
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

  defp signed_out(:ok), do: :ok

  defp signed_out({:error, reason}) do
    Logger.warning("could not sign out of ChatGPT at #{Store.path(@name)}: #{inspect(reason)}")
    {:error, :sign_out_failed}
  end

  defp token(%{credential: %Credential{} = credential} = record, on_expired) do
    cond do
      not OpenAI.plan_usage_enabled?(credential) -> error(:plan_usage_disabled)
      Credential.expired?(credential) -> on_expired.(record)
      true -> {:ok, credential.access_token}
    end
  end

  defp token(_record, _on_expired), do: error(:signed_out)

  defp refresh_under_lease(_record) do
    case Lease.with_lease(@name, fn -> token(read(), &refresh/1) end, []) do
      {:error, :lease_timeout} -> error(:refresh_failed)
      result -> result
    end
  end

  defp refresh(record) do
    case OpenAI.refresh(record.credential) do
      {:ok, credential} ->
        with :ok <- write(%{record | credential: credential}), do: {:ok, credential.access_token}

      {:error, %OAuthFailed{code: "invalid_grant" <> _}} ->
        drop(record)

      {:error, %OAuthFailed{code: "refresh_token_" <> _}} ->
        drop(record)

      {:error, _reason} ->
        error(:refresh_failed)
    end
  end

  defp drop(record) do
    with :ok <- write(%{record | credential: nil}), do: error(:relogin)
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

  defp error(reason), do: {:error, %ChatGPTError{reason: reason}}
end
