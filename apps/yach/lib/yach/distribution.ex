defmodule Yach.Distribution do
  @moduledoc """
  Loopback Erlang distribution for the host and its plugin peers.

  The host becomes a distributed node with a random name and cookie bound to
  127.0.0.1 through the default epmd. The cookie is set right after
  `:net_kernel.start/2`; until then the node carries the default cookie from
  `~/.erlang.cookie`, which `erl` creates if missing. Peers are started with `:peer` using the
  bundled toolchain, the same cookie, fixed lean VM flags and only the code
  paths handed to them, so they never see the host's applications.
  """

  alias Yach.Toolchain

  @vm_flags ~w(+S 1 +SDcpu 1 +SDio 1 +P 32768 +Q 4096)
  @loopback {127, 0, 0, 1}

  @doc """
  Makes this node distributed on loopback if it is not yet. An already
  distributed node must be bound to loopback or plugin boot is refused.
  """
  @spec ensure_started() :: :ok | {:error, :non_loopback | term()}
  def ensure_started do
    cond do
      not Node.alive?() -> start()
      loopback?() and :net_kernel.longnames() -> :ok
      true -> {:error, :non_loopback}
    end
  end

  defp loopback?, do: Application.get_env(:kernel, :inet_dist_use_interface) == @loopback

  defp start do
    Application.put_env(:kernel, :inet_dist_use_interface, @loopback)
    name = :"yach_#{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}@127.0.0.1"

    case :net_kernel.start(name, %{name_domain: :longnames}) do
      {:ok, _pid} ->
        Node.set_cookie(
          String.to_atom(Base.encode32(:crypto.strong_rand_bytes(32), padding: false))
        )

        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "The peer node name for plugin instance `number`."
  @spec node_name(pos_integer()) :: node()
  def node_name(number) when is_integer(number), do: :"yach_plugin_#{number}@127.0.0.1"

  @doc "The peer node name for build job `job`."
  @spec build_node_name(pos_integer()) :: node()
  def build_node_name(job) when is_integer(job), do: :"yach_build_#{job}@127.0.0.1"

  @doc "Starts a linked peer named `name` whose code path is exactly `ebins`."
  @spec start_peer(node(), [Path.t()], keyword()) :: {:ok, pid(), node()} | {:error, term()}
  def start_peer(name, ebins, opts) do
    home = Keyword.fetch!(opts, :home)
    [short, host] = name |> Atom.to_string() |> String.split("@")

    args =
      Toolchain.boot_args() ++
        Enum.flat_map(ebins, &["-pa", &1]) ++
        ["-setcookie", Atom.to_string(Node.get_cookie())] ++
        ["-kernel", "inet_dist_use_interface", "{127,0,0,1}"] ++ @vm_flags

    env =
      for {key, value} <- Toolchain.env(home),
          do: {String.to_charlist(key), if(value, do: String.to_charlist(value), else: false)}

    with {:ok, _root} <- Toolchain.ensure_root(home) do
      :peer.start_link(%{
        name: String.to_atom(short),
        host: String.to_charlist(host),
        longnames: true,
        exec: {String.to_charlist(Toolchain.erl()), []},
        args: Enum.map(args, &String.to_charlist/1),
        env: env
      })
    end
  end

  @doc "Stops a peer started with `start_peer/3`; a peer that is already gone is fine."
  @spec stop_peer(pid()) :: :ok
  def stop_peer(peer) do
    :peer.stop(peer)
  catch
    :exit, _ -> :ok
  end
end
