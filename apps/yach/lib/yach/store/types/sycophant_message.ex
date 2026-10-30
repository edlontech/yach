defmodule Yach.Store.Types.SycophantMessage do
  @moduledoc "Stores a Sycophant message as a JSON map in SQLite."
  use Ecto.Type
  alias Sycophant.Serializable.Decoder

  @impl true
  def type, do: :map

  @impl true
  def cast(%Sycophant.Message{} = message), do: {:ok, message}
  def cast(%{} = map), do: load(map)
  def cast(_), do: :error

  @impl true
  def dump(%Sycophant.Message{} = message), do: {:ok, Sycophant.Serializable.to_map(message)}
  def dump(_), do: :error

  @impl true
  def load(%{} = map), do: {:ok, Decoder.from_map(map)}
  def load(_), do: :error
end
