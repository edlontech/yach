defmodule Yach.Auth.ChatGPT do
  @moduledoc """
  The single in-VM owner of ChatGPT plan tokens.

  The credential file is the source of truth and is read on every request, so a
  login, logout, or refresh by another VM is seen at once. No credential is ever
  held in process state.

  The host ID in the credential file identifies this installation to OpenAI. A
  Yach home copied to another machine reuses it; delete `~/.yach/auth/` on the
  copy.
  """
  use GenServer

  require Logger

  alias Sycophant.Error.Invalid.OAuthFailed
  alias Sycophant.OAuth.Credential
  alias Sycophant.OAuth.OpenAI
  alias Yach.Auth.Lease
  alias Yach.Auth.Store
  alias Yach.Error.Provider.ChatGPT, as: ChatGPTError

  @name "openai_chatgpt"

  @doc "Starts the token owner registered under this module's name."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Returns a valid access token, refreshing under the lease when it is about to expire."
  @spec access_token() :: {:ok, String.t()} | {:error, ChatGPTError.t()}
  def access_token do
    GenServer.call(__MODULE__, :access_token, 60_000)
  catch
    :exit, _reason -> error(:refresh_failed)
  end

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

  @doc "Lists the account's models, or `[]` with a warning when they cannot be listed."
  @spec models() :: [%{slug: String.t(), display_name: String.t()}]
  def models do
    with {:ok, token} <- access_token(),
         {:ok, models} <- OpenAI.list_models(token) do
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

  @impl true
  def init(_opts), do: {:ok, %{}}

  @impl true
  def handle_call(:access_token, _from, state) do
    {:reply, token(read(), &refresh_under_lease/1), state}
  end

  def handle_call(:logout, _from, state) do
    reply =
      case read() do
        %{credential: %Credential{} = credential} ->
          _ = OpenAI.revoke(credential)
          signed_out(Lease.with_lease(@name, fn -> sign_out(read()) end, []))

        _signed_out ->
          :ok
      end

    {:reply, reply, state}
  end

  @impl true
  def format_status(%{state: %{session: _session} = state} = status),
    do: %{status | state: %{state | session: :redacted}}

  def format_status(status), do: status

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
