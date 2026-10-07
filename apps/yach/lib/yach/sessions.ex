defmodule Yach.Sessions do
  @moduledoc "Starts, resumes, forks and stops persistent sessions on this node."
  use DynamicSupervisor

  alias Yach.Error.Invalid.MessageNotFound
  alias Yach.Error.Invalid.SessionNotFound
  alias Yach.Session.Registry
  alias Yach.Store

  def start_link(opts), do: DynamicSupervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts), do: DynamicSupervisor.init(strategy: :one_for_one)

  @spec start(keyword()) :: {:ok, String.t()} | {:error, term()}
  def start(opts) do
    id = Ecto.UUID.generate()

    with {:ok, session} <-
           Store.insert_session(%{
             id: id,
             root_session_id: id,
             model: Keyword.fetch!(opts, :model),
             cwd: Keyword.get(opts, :cwd) || File.cwd!(),
             system_prompt: Keyword.get(opts, :system_prompt)
           }) do
      start_child(session, opts)
    end
  end

  @spec resume(String.t()) :: {:ok, String.t()} | {:error, SessionNotFound.t()}
  def resume(id) do
    case Registry.whereis({:server, id}) do
      pid when is_pid(pid) ->
        {:ok, id}

      nil ->
        case Store.fetch_session(id) do
          {:ok, session} -> start_child(session, [])
          :error -> {:error, %SessionNotFound{session_id: id}}
        end
    end
  end

  @spec fork(String.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def fork(id, message_id) do
    with {:ok, session} <- find_session(id),
         {:ok, message} <- find_message(message_id),
         {:ok, owner} <- Store.fetch_session(message.session_id),
         true <- owner.root_session_id == session.root_session_id do
      fork_id = Ecto.UUID.generate()

      with {:ok, fork} <-
             Store.insert_session(%{
               id: fork_id,
               root_session_id: session.root_session_id,
               model: session.model,
               system_prompt: session.system_prompt,
               cwd: session.cwd,
               head_message_id: message_id
             }) do
        start_child(fork, [])
      end
    else
      false -> {:error, %MessageNotFound{message_id: message_id}}
      :error -> {:error, %MessageNotFound{message_id: message_id}}
      error -> error
    end
  end

  @spec stop(String.t()) :: :ok
  def stop(id) do
    case Registry.whereis({:supervisor, id}) do
      nil -> :ok
      pid -> DynamicSupervisor.terminate_child(__MODULE__, pid)
    end
  end

  @spec list() :: [map()]
  def list do
    Enum.map(Store.list_sessions(), fn session ->
      Map.take(session, [:id, :root_session_id, :model, :updated_at])
    end)
  end

  defp find_session(id) do
    case Store.fetch_session(id) do
      {:ok, session} -> {:ok, session}
      :error -> {:error, %SessionNotFound{session_id: id}}
    end
  end

  defp find_message(id) do
    case Store.fetch_message(id) do
      {:ok, message} -> {:ok, message}
      :error -> {:error, %MessageNotFound{message_id: id}}
    end
  end

  defp start_child(session, opts) do
    case DynamicSupervisor.start_child(
           __MODULE__,
           {Yach.Session.Supervisor,
            session: session,
            opts: [tool_timeout: opts[:tool_timeout], command_timeout: opts[:command_timeout]]}
         ) do
      {:ok, _pid} -> {:ok, session.id}
      {:error, {:already_started, _pid}} -> {:ok, session.id}
      error -> error
    end
  end
end
