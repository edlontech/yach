defmodule Yach.Plugin.Node do
  @moduledoc """
  Owns one running plugin peer.

  Starts the peer in a continuation so unrelated instances boot concurrently,
  bootstraps it, checks that the manifest it reports is the one that was
  installed, asks the catalog to clear its names, and registers its tools and
  commands under this process so they vanish the moment this process stops.
  Every failure is reported to the catalog once, tagged with this owner's pid,
  and ends in a `:normal` stop; the catalog alone decides whether to start
  another owner, so the child is `:temporary`.
  """
  use GenServer, restart: :temporary

  alias Yach.Distribution
  alias Yach.Plugin.Build
  alias Yach.Plugin.Call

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

      GenServer.cast(
        state.catalog,
        {:node_ready, state.key, self(), node, hooks(state), listeners(state)}
      )

      {:noreply, state}
    else
      {:error, reason} ->
        GenServer.cast(state.catalog, {:node_failed, state.key, self(), format(reason)})
        {:stop, :normal, state}
    end
  end

  defp activate(state) do
    with {:ok, result} <- Build.bootstrap(state.node, elem(state.key, 1)),
         :ok <- same_manifest(result["manifest"], state.manifest),
         :ok <- GenServer.call(state.catalog, {:check_names, state.key, names(state.manifest)}) do
      register(state)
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

  defp same_manifest(reported, installed) when reported == installed, do: :ok
  defp same_manifest(_reported, _installed), do: {:error, "manifest changed; reinstall"}

  defp names(manifest) do
    {Enum.map(manifest["tools"], & &1["name"]), Enum.map(manifest["commands"], & &1["name"])}
  end

  defp register(%{key: {scope, id}, node: node, manifest: manifest}) do
    tools =
      for tool <- manifest["tools"] do
        entry = %Yach.Tool.Entry{
          spec: tool,
          dispatch: {Call, :tool, [node, "tool:" <> tool["name"], id]}
        }

        Yach.Tool.Registry.register_scoped(entry, scope, id)
      end

    commands =
      for command <- manifest["commands"] do
        entry = %Yach.Command.Entry{
          name: command["name"],
          description: command["description"],
          dispatch: {Call, :command, [node, "command:" <> command["name"], id]}
        }

        Yach.Command.Registry.register_scoped(entry, scope, id)
      end

    Enum.find(tools ++ commands, :ok, &(&1 != :ok))
  end

  defp hooks(%{key: {_scope, id}, node: node, manifest: manifest}) do
    for hook <- manifest["hooks"] do
      %{
        plugin_id: id,
        hook_id: hook["id"],
        event: hook["event"],
        timeout: hook["timeout"],
        node: node
      }
    end
  end

  defp listeners(%{key: {_scope, id}, node: node, manifest: manifest}) do
    for listener <- manifest["listeners"] do
      %{
        plugin_id: id,
        listener_id: listener["id"],
        event: listener["event"],
        timeout: listener["timeout"],
        node: node
      }
    end
  end

  defp format(reason) when is_binary(reason), do: reason
  defp format(reason), do: inspect(reason)
end
