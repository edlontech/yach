defmodule Yach.Store do
  @moduledoc "SQLite-backed session and message tree operations."
  import Ecto.Query

  alias Yach.Repo
  alias Yach.Store.Message
  alias Yach.Store.Session

  @spec insert_session(map()) :: {:ok, Session.t()} | {:error, Ecto.Changeset.t()}
  def insert_session(attrs), do: %Session{} |> Session.changeset(attrs) |> Repo.insert()

  @spec fetch_session(String.t()) :: {:ok, Session.t()} | :error
  def fetch_session(id) do
    case Repo.get(Session, id) do
      nil -> :error
      session -> {:ok, session}
    end
  end

  @spec update_session(Session.t(), map()) :: {:ok, Session.t()} | {:error, Ecto.Changeset.t()}
  def update_session(session, attrs), do: session |> Session.changeset(attrs) |> Repo.update()

  @spec list_sessions() :: [Session.t()]
  def list_sessions, do: Repo.all(from s in Session, order_by: [desc: s.updated_at])

  @spec insert_message(map()) :: {:ok, Message.t()} | {:error, term()}
  def insert_message(attrs) do
    attrs = Map.put(attrs, :id, Ecto.UUID.generate())

    Repo.transaction(fn ->
      {count, _} =
        Repo.update_all(
          from(s in Session, where: s.id == ^attrs.session_id),
          set: [head_message_id: attrs.id, updated_at: DateTime.utc_now()]
        )

      if count == 0, do: Repo.rollback(:session_not_found)

      case %Message{} |> Message.changeset(attrs) |> Repo.insert() do
        {:ok, row} -> row
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @spec fetch_message(String.t()) :: {:ok, Message.t()} | :error
  def fetch_message(id) do
    case Repo.get(Message, id) do
      nil -> :error
      message -> {:ok, message}
    end
  end
end
