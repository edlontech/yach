defmodule Yach.Store do
  @moduledoc "SQLite-backed session and message tree operations."
  import Ecto.Query

  alias Yach.Repo
  alias Yach.Store.McpCatalog
  alias Yach.Store.Message
  alias Yach.Store.PluginInstall
  alias Yach.Store.Session
  alias Yach.Store.TrustedProject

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

  @spec trusted?(String.t()) :: boolean()
  def trusted?(root), do: Repo.exists?(from t in TrustedProject, where: t.root == ^root)

  @spec trust(String.t()) :: :ok | {:error, Ecto.Changeset.t()}
  def trust(root) do
    %TrustedProject{root: root, trusted_at: DateTime.utc_now()}
    |> Repo.insert(on_conflict: :nothing)
    |> case do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  @spec untrust(String.t()) :: :ok
  def untrust(root) do
    Repo.delete_all(from t in TrustedProject, where: t.root == ^root)
    :ok
  end

  @spec upsert_plugin_install(map()) :: {:ok, PluginInstall.t()} | {:error, Ecto.Changeset.t()}
  def upsert_plugin_install(attrs) do
    %PluginInstall{}
    |> PluginInstall.changeset(attrs)
    |> Repo.insert(
      on_conflict: {:replace_all_except, [:scope_key, :plugin_id]},
      conflict_target: [:scope_key, :plugin_id]
    )
  end

  @spec list_plugin_installs([String.t()]) :: [PluginInstall.t()]
  def list_plugin_installs(scope_keys) do
    Repo.all(
      from i in PluginInstall,
        where: i.scope_key in ^scope_keys,
        order_by: [i.scope_key, i.plugin_id]
    )
  end

  @spec upsert_mcp_catalog(map()) :: {:ok, McpCatalog.t()} | {:error, Ecto.Changeset.t()}
  def upsert_mcp_catalog(attrs) do
    %McpCatalog{}
    |> McpCatalog.changeset(attrs)
    |> Repo.insert(
      on_conflict: {:replace_all_except, [:scope_key, :server_id]},
      conflict_target: [:scope_key, :server_id]
    )
  end

  @spec list_mcp_catalogs([String.t()]) :: [McpCatalog.t()]
  def list_mcp_catalogs(scope_keys) do
    Repo.all(
      from c in McpCatalog,
        where: c.scope_key in ^scope_keys,
        order_by: [c.scope_key, c.server_id]
    )
  end

  @spec delete_mcp_catalog(String.t(), String.t()) :: :ok
  def delete_mcp_catalog(scope_key, server_id) do
    Repo.delete_all(
      from c in McpCatalog, where: c.scope_key == ^scope_key and c.server_id == ^server_id
    )

    :ok
  end

  @spec delete_plugin_install(String.t(), String.t()) :: :ok
  def delete_plugin_install(scope_key, plugin_id) do
    Repo.delete_all(
      from i in PluginInstall, where: i.scope_key == ^scope_key and i.plugin_id == ^plugin_id
    )

    :ok
  end
end
