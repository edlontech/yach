defmodule Yach.Distribution do
  @moduledoc """
  Loopback Erlang distribution for the host and its plugin peers.

  The host becomes a distributed node with a random name and cookie bound to
  127.0.0.1. No epmd daemon is used: `Yach.Distribution.Epmd` lets the host
  listen on an OS-assigned port, and peers dial that port directly with
  `-dist_listen false`, which also makes them hidden, so plugins are not
  connected to each other. This is isolation against accidents, not a
  security boundary: a peer shares the cookie and can call into the host. The
  cookie is set right after `:net_kernel.start/2`; until then
  the node carries the default cookie from `~/.erlang.cookie`, which `erl`
  creates if missing. Peers are started with `:peer` using the bundled
  toolchain, the same cookie, fixed lean VM flags and only the code paths
  handed to them, so they never see the host's applications.
  """

  alias Yach.Distribution.Epmd
  alias Yach.Toolchain

  @vm_flags ~w(+S 1 +SDcpu 1 +SDio 1 +P 32768 +Q 4096)
  @loopback {127, 0, 0, 1}

  @doc """
  Makes this node distributed on loopback if it is not yet. Distribution
  started outside this module (for example `--sname`) refuses plugin boot.
  """
  @spec ensure_started() :: :ok | {:error, :external_distribution | term()}
  def ensure_started do
    cond do
      not Node.alive?() -> start()
      Epmd.port() -> :ok
      true -> {:error, :external_distribution}
    end
  end

  defp start do
    Application.put_env(:kernel, :inet_dist_use_interface, @loopback)
    Application.put_env(:kernel, :epmd_module, Epmd)
    name = :"yach_#{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}@127.0.0.1"

    cookie = String.to_atom(Base.encode32(:crypto.strong_rand_bytes(32), padding: false))

    with {:ok, _pid} <- :net_kernel.start(name, %{name_domain: :longnames}) do
      Node.set_cookie(cookie)
      :ok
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
        ["-start_epmd", "false", "-dist_listen", "false"] ++
        ["-erl_epmd_port", Integer.to_string(Epmd.port())] ++ @vm_flags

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
