defmodule Yach.Session.Registry do
  @moduledoc "Unique names for each session's supervisor, task supervisor and server."

  def child_spec(_opts), do: Registry.child_spec(keys: :unique, name: __MODULE__)

  @spec via(term()) :: {:via, Registry, {__MODULE__, term()}}
  def via(key), do: {:via, Registry, {__MODULE__, key}}

  @spec whereis(term()) :: pid() | nil
  def whereis(key) do
    case Registry.lookup(__MODULE__, key) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end
end
