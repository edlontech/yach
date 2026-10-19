defmodule Yach.Permissions.Mode do
  @moduledoc "Explicit permission modes and the default for new sessions."
  @type t :: :ask | :auto | :yolo

  @doc "Parses a mode without interning untrusted atoms."
  @spec parse(String.t() | nil) :: {:ok, t()} | :error
  def parse(nil), do: {:ok, :ask}
  def parse("ask"), do: {:ok, :ask}
  def parse("auto"), do: {:ok, :auto}
  def parse("yolo"), do: {:ok, :yolo}
  def parse(_), do: :error

  @doc "Uses YACH_MODE for fresh sessions, falling back to ask."
  @spec default() :: t()
  def default do
    case parse(System.get_env("YACH_MODE")) do
      {:ok, mode} -> mode
      :error -> :ask
    end
  end

  @doc "Cycles ask, auto, yolo."
  @spec next(t()) :: t()
  def next(:ask), do: :auto
  def next(:auto), do: :yolo
  def next(:yolo), do: :ask
end
