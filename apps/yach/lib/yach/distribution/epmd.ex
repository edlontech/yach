defmodule Yach.Distribution.Epmd do
  @moduledoc """
  Host-side `epmd_module` that removes the need for an epmd daemon.

  The host listens on an OS-assigned port and records it when the
  distribution layer registers the node. Plugin peers never listen; they dial
  the host on that port (passed as `-erl_epmd_port`), so the host never has
  to look a peer up and `port_please/2` always answers `:noport`.
  """

  @doc false
  def start_link, do: :ignore

  @doc false
  def listen_port_please(_name, _host), do: {:ok, 0}

  @doc false
  def register_node(_name, port, _family) do
    :persistent_term.put(__MODULE__, port)
    {:ok, :rand.uniform(3)}
  end

  @doc false
  def port_please(_name, _host), do: :noport

  @doc false
  def names(_host), do: {:error, :address}

  @doc "The port the host listens on, or `nil` if this module did not start distribution."
  @spec port() :: :inet.port_number() | nil
  def port, do: :persistent_term.get(__MODULE__, nil)
end
