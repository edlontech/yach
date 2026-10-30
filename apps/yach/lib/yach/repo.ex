defmodule Yach.Repo do
  @moduledoc """
  The SQLite repository, with the sqlite-vec extension preloaded.
  """
  use Ecto.Repo,
    otp_app: :yach,
    adapter: Ecto.Adapters.SQLite3

  @doc "Adds the sqlite-vec extension to the connection's load list."
  @impl true
  def init(_type, config) do
    extensions = [SqliteVec.path() | Keyword.get(config, :load_extensions, [])] |> Enum.uniq()
    {:ok, Keyword.put(config, :load_extensions, extensions)}
  end
end
