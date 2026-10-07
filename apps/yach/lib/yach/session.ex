defmodule Yach.Session do
  @moduledoc "Client-facing operations on a supervised session."
  alias Yach.Error.Invalid.SessionBusy
  alias Yach.Error.Invalid.SessionNotFound
  alias Yach.Session.PubSub
  alias Yach.Session.Registry

  @spec subscribe(String.t()) :: :ok
  def subscribe(id), do: PubSub.subscribe(id)

  @spec unsubscribe(String.t()) :: :ok
  def unsubscribe(id), do: PubSub.unsubscribe(id)

  @spec prompt(String.t(), String.t()) :: :ok | {:error, SessionBusy.t() | SessionNotFound.t()}
  def prompt(id, text), do: call(id, {:prompt, text})

  @spec cancel(String.t()) :: :ok | {:error, SessionNotFound.t()}
  def cancel(id), do: call(id, :cancel)

  @spec history(String.t()) :: [Yach.Store.Message.t()] | {:error, SessionNotFound.t()}
  def history(id), do: call(id, :history)

  @spec status(String.t()) :: atom() | {:error, SessionNotFound.t()}
  def status(id), do: call(id, :status)

  @spec info(String.t()) ::
          %{id: String.t(), root_session_id: String.t(), model: String.t(), cwd: Path.t()}
          | {:error, SessionNotFound.t()}
  def info(id), do: call(id, :info)

  defp call(id, request) do
    case Registry.whereis({:server, id}) do
      nil -> {:error, %SessionNotFound{session_id: id}}
      pid -> GenStateMachine.call(pid, request)
    end
  end
end
