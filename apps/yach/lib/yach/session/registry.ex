defmodule Yach.Session.Registry do
  @moduledoc "Unique names for each session's supervisor, task supervisor and server."

  def child_spec(_opts), do: Registry.child_spec(keys: :unique, name: __MODULE__)

  @spec via(term()) :: {:via, Registry, {__MODULE__, term()}}
  def via(key), do: {:via, Registry, {__MODULE__, key}}

  @doc """
  The live process registered under `key`, or nil. A process that just died
  stays in the registry until it processes the exit, so a plain lookup could
  return a dead pid right after `Yach.Sessions.stop/1`.
  """
  @spec whereis(term()) :: pid() | nil
  def whereis(key) do
    case Registry.whereis_name({__MODULE__, key}) do
      :undefined -> nil
      pid -> pid
    end
  end
end
