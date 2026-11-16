defmodule Yach.Plugin.Node do
  @moduledoc """
  Owns one running plugin peer.

  Starts the peer in a continuation so unrelated instances boot concurrently,
  bootstraps it, and checks that it speaks this host's wire version and
  reports the manifest that was installed. The catalog derives everything the
  plugin contributes from that installed manifest, so this process only
  reports the node name. Every failure is reported to the catalog once,
  tagged with this owner's pid, and ends in a `:normal` stop; the catalog
  alone decides whether to start another owner, so the child is `:temporary`.
  """
  use GenServer, restart: :temporary

  alias Yach.Distribution
  alias Yach.Plugin.Build

  @type instance :: %{
          key: {String.t(), String.t()},
          number: pos_integer(),
          artifact_dir: Path.t(),
          manifest: map(),
          home: Path.t(),
          catalog: pid() | atom()
        }

  @doc "Starts the owner for the required `:instance`, booting its plugin peer asynchronously."
  def start_link(opts), do: GenServer.start_link(__MODULE__, Keyword.fetch!(opts, :instance))

  @impl true
  def init(instance) do
    Process.flag(:trap_exit, true)
    {:ok, Map.merge(instance, %{peer: nil, node: nil}), {:continue, :boot}}
  end

  @impl true
  def handle_continue(:boot, state) do
    ebins = Build.ebins(state.artifact_dir)

    with :ok <- Distribution.ensure_started(),
         {:ok, peer, node} <-
           Distribution.start_peer(Distribution.node_name(state.number), ebins, home: state.home),
         state = %{state | peer: peer, node: node},
         :ok <- activate(state) do
      Node.monitor(node, true)
      GenServer.cast(state.catalog, {:node_ready, state.key, self(), node})
      {:noreply, state}
    else
      {:error, reason} ->
        GenServer.cast(state.catalog, {:node_failed, state.key, self(), format(reason)})
        {:stop, :normal, state}
    end
  end

  defp activate(%{key: {_scope, id}} = state) do
    with {:ok, result} <- Build.bootstrap(state.node, id),
         :ok <- same_wire(result["wire_version"], id),
         :ok <- same_manifest(result["manifest"], state.manifest) do
      :ok
    else
      {:error, _} = error ->
        Distribution.stop_peer(state.peer)
        error
    end
  end

  @impl true
  def handle_info({:nodedown, node}, %{node: node} = state), do: down(state)
  def handle_info({:EXIT, peer, _reason}, %{peer: peer} = state), do: down(state)
  def handle_info(_message, state), do: {:noreply, state}

  defp down(state) do
    GenServer.cast(state.catalog, {:node_down, state.key, self()})
    {:stop, :normal, %{state | peer: nil}}
  end

  @impl true
  def terminate(_reason, %{peer: peer}) when is_pid(peer), do: Distribution.stop_peer(peer)
  def terminate(_reason, _state), do: :ok

  defp same_wire(wire, id) do
    if wire == Yach.SDK.wire_version(),
      do: :ok,
      else: {:error, "built for wire version #{inspect(wire)}; run `yach plugins update #{id}`"}
  end

  defp same_manifest(reported, installed) when reported == installed, do: :ok
  defp same_manifest(_reported, _installed), do: {:error, "manifest changed; reinstall"}

  defp format(reason) when is_binary(reason), do: reason
  defp format(reason), do: inspect(reason)
end
