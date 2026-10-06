defmodule Yach.Repo do
  use Ecto.Repo,
    otp_app: :yach,
    adapter: Ecto.Adapters.SQLite3

  @impl true
  def init(_type, config) do
    extensions = [SqliteVec.path() | Keyword.get(config, :load_extensions, [])] |> Enum.uniq()
    {:ok, Keyword.put(config, :load_extensions, extensions)}
  end
end
