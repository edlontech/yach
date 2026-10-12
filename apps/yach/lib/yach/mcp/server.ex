defmodule Yach.MCP.Server do
  @moduledoc """
  Owns the Anubis client of one declared MCP server in one scope.

  Clients start on demand: `ensure_ready/3` from `:stopped` or `:failed`
  resolves environment references, starts an `Anubis.Client` tree under
  `Yach.MCP.ClientSupervisor`, waits for the handshake and the tool list in a
  task, hands the catalog to `Yach.MCP.Catalog.put_catalog/4` and replies to
  every caller that arrived while it was `:starting`. Calls themselves run
  in the caller; the owner only tracks
  in-flight callers (`checkout/2`, `checkin/1`) and stops a lazy client once
  the last one leaves and `idle_timeout` passes.

  The owner monitors the client GenServer, not the Anubis tree: Anubis
  restarts a crashed transport on its own, so on `:DOWN` the owner tears the
  whole tree down and becomes `:stopped`, and the next call starts fresh.
  Resolved secrets only exist while the client is being started; this state
  keeps the declaration with its `{:env, name}` references.

  The client name sent to the server is `yach-<id>-<scope hash>`: Anubis keys
  a named, private ETS table on it, so two clients sharing a name cannot run
  at the same time.
  """
  use GenServer

  alias Yach.Error.Tool.Failed
  alias Yach.MCP.Config

  @type status :: :stopped | :starting | :ready | :failed

  @doc "The registered name of the owner for `server_id` in `scope_key`."
  @spec name(String.t(), String.t()) :: GenServer.name()
  def name(scope_key, server_id),
    do: {:via, Registry, {Yach.MCP.Registry, {scope_key, server_id}}}

  @doc "Starts the owner for `declaration:` in `scope_key:`, registered under `name/2`."
  def start_link(opts) do
    declaration = Keyword.fetch!(opts, :declaration)
    scope_key = Keyword.fetch!(opts, :scope_key)

    GenServer.start_link(__MODULE__, {declaration, scope_key},
      name: name(scope_key, declaration.id)
    )
  end

  @doc """
  Returns the client pid, starting the client when needed. The start waits at
  most `min(start_timeout, budget_ms)`; `reason` tags the start telemetry.
  """
  @spec ensure_ready(GenServer.name(), pos_integer(), atom()) ::
          {:ok, pid()} | {:error, Exception.t()}
  def ensure_ready(server, budget_ms, reason \\ :call),
    do: GenServer.call(server, {:ensure_ready, budget_ms, reason}, budget_ms + 1_000)

  @doc "Records the calling process as an in-flight caller and holds the client up."
  @spec checkout(GenServer.name(), Yach.Tool.context()) :: :ok
  def checkout(server, context), do: GenServer.call(server, {:checkout, context})

  @doc "Releases the calling process's oldest checkout."
  @spec checkin(GenServer.name()) :: :ok
  def checkin(server), do: GenServer.call(server, :checkin)

  @doc """
  Stops the client, whatever its status. A `:probe` stop is skipped while a
  caller is in flight, so a finishing probe never cuts off a real call.
  """
  @spec stop(GenServer.name(), atom()) :: :ok
  def stop(server, reason), do: GenServer.call(server, {:stop, reason})

  @doc "The owner's status, its failure reason and the number of in-flight callers."
  @spec status(GenServer.name()) :: %{
          status: status(),
          reason: String.t() | nil,
          in_flight: non_neg_integer()
        }
  def status(server), do: GenServer.call(server, :status)

  @doc """
  The context of the oldest in-flight caller, and whether other callers are
  in flight too (so the choice is a guess), or `:none`.
  """
  @spec elicit(GenServer.name()) :: {:ok, Yach.Tool.context(), boolean()} | :none
  def elicit(server), do: GenServer.call(server, :elicit)

  @impl true
  def init({declaration, scope_key}) do
    Process.flag(:trap_exit, true)

    {:ok,
     %{
       declaration: declaration,
       scope_key: scope_key,
       status: :stopped,
       reason: nil,
       client: nil,
       client_ref: nil,
       client_tree: nil,
       waiters: [],
       in_flight: [],
       idle_ref: nil
     }}
  end

  @impl true
  def handle_call({:ensure_ready, _budget, _reason}, _from, %{status: :ready} = s),
    do: {:reply, {:ok, s.client}, s}

  def handle_call({:ensure_ready, budget, _reason}, from, %{status: :starting} = s),
    do: {:noreply, %{s | waiters: [waiter(from, budget) | s.waiters]}}

  def handle_call({:ensure_ready, budget, reason}, from, s) do
    telemetry(:start, s, reason)

    case start_client(s) do
      {:ok, tree, client} ->
        owner = self()
        timeout = min(s.declaration.start_timeout, budget)
        Task.start(fn -> send(owner, {:booted, client, await_and_list(client, timeout)}) end)

        {:noreply,
         %{
           s
           | status: :starting,
             reason: nil,
             client: client,
             client_ref: Process.monitor(client),
             client_tree: tree,
             waiters: [waiter(from, budget)]
         }}

      {:error, message} ->
        {:reply, {:error, failed(s, message)}, %{s | status: :failed, reason: message}}
    end
  end

  def handle_call({:checkout, context}, {pid, _tag}, s) do
    entry = %{pid: pid, ref: Process.monitor(pid), context: context}
    {:reply, :ok, cancel_idle(%{s | in_flight: s.in_flight ++ [entry]})}
  end

  def handle_call(:checkin, {pid, _tag}, s) do
    case Enum.find(s.in_flight, &(&1.pid == pid)) do
      nil -> {:reply, :ok, s}
      entry -> {:reply, :ok, release(s, entry)}
    end
  end

  def handle_call({:stop, :probe}, _from, %{in_flight: [_ | _]} = s), do: {:reply, :ok, s}
  def handle_call({:stop, reason}, _from, s), do: {:reply, :ok, do_stop(s, reason)}

  def handle_call(:status, _from, s),
    do: {:reply, %{status: s.status, reason: s.reason, in_flight: length(s.in_flight)}, s}

  def handle_call(:elicit, _from, %{in_flight: [oldest | rest]} = s),
    do: {:reply, {:ok, oldest.context, rest != []}, s}

  def handle_call(:elicit, _from, s), do: {:reply, :none, s}

  @impl true
  def handle_info({:booted, client, {:ok, tools, info}}, %{client: client} = s) do
    Yach.MCP.Catalog.put_catalog(s.scope_key, s.declaration.id, tools, info)
    register_elicitation(client, name(s.scope_key, s.declaration.id))
    reply_waiters(s, {:ok, client})
    {:noreply, arm_idle(%{s | status: :ready, waiters: []})}
  end

  def handle_info({:booted, client, {:error, message}}, %{client: client} = s) do
    reply_waiters(s, {:error, failed(s, message)})
    s = stop_tree(%{s | waiters: []})
    {:noreply, %{s | status: :failed, reason: message}}
  end

  def handle_info({:booted, _stale, _result}, s), do: {:noreply, s}

  def handle_info({:waiter_timeout, from}, s) do
    case Enum.split_with(s.waiters, &(&1.from == from)) do
      {[], _} ->
        {:noreply, s}

      {[_], rest} ->
        GenServer.reply(from, {:error, failed(s, "timed out waiting for the server to start")})
        {:noreply, %{s | waiters: rest}}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{client_ref: ref} = s) do
    {:noreply, do_stop(%{s | client_ref: nil}, :down)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, s) do
    case Enum.find(s.in_flight, &(&1.ref == ref)) do
      nil -> {:noreply, s}
      entry -> {:noreply, release(s, entry)}
    end
  end

  def handle_info({:idle, ref}, %{idle_ref: ref, in_flight: []} = s),
    do: {:noreply, do_stop(s, :idle)}

  def handle_info({:idle, _ref}, s), do: {:noreply, s}
  def handle_info({:EXIT, _pid, _reason}, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, s), do: stop_tree(s)

  defp start_client(%{declaration: declaration, scope_key: key}) do
    with {:ok, transport} <- resolve_transport(declaration.transport) do
      client_name = {:via, Registry, {Yach.MCP.Registry, {key, declaration.id, :client}}}

      opts = [
        name: client_name,
        transport_name: {:via, Registry, {Yach.MCP.Registry, {key, declaration.id, :transport}}},
        transport: transport,
        client_info: %{
          "name" => "yach-#{declaration.id}-#{:erlang.phash2(key)}",
          "version" => Application.spec(:yach, :vsn) |> to_string()
        },
        capabilities: %{"elicitation" => %{}}
      ]

      spec = Supervisor.child_spec({Anubis.Client, opts}, restart: :temporary)

      case DynamicSupervisor.start_child(Yach.MCP.ClientSupervisor, spec) do
        {:ok, tree} -> {:ok, tree, GenServer.whereis(client_name)}
        {:error, reason} -> {:error, "could not start client: #{inspect(reason)}"}
      end
    end
  end

  defp resolve_transport({:stdio, stdio}) do
    with {:ok, args} <- resolve_all(stdio.args),
         {:ok, env} <- resolve_all(stdio.env) do
      opts = [command: stdio.command, args: args, env: Map.new(env)]
      {:ok, {:stdio, if(stdio.cwd, do: [{:cwd, stdio.cwd} | opts], else: opts)}}
    end
  end

  defp resolve_transport({:http, http}) do
    with {:ok, url} <- Config.resolve(http.url),
         {:ok, headers} <- resolve_all(http.headers) do
      uri = URI.parse(url)
      path = if uri.query, do: "#{uri.path || "/"}?#{uri.query}", else: uri.path || "/"

      {:ok,
       {:streamable_http,
        base_url: "#{uri.scheme}://#{uri.authority}", mcp_path: path, headers: Map.new(headers)}}
    end
  end

  defp resolve_all(values) do
    Enum.reduce_while(values, {:ok, []}, fn item, {:ok, acc} ->
      {wrap, value} =
        case item do
          {key, value} when is_binary(key) -> {&{key, &1}, value}
          value -> {& &1, value}
        end

      case Config.resolve(value) do
        {:ok, resolved} -> {:cont, {:ok, [wrap.(resolved) | acc]}}
        error -> {:halt, error}
      end
    end)
    |> then(fn result -> with {:ok, acc} <- result, do: {:ok, Enum.reverse(acc)} end)
  end

  defp await_and_list(client, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    left = fn -> max(deadline - System.monotonic_time(:millisecond), 1) end

    with :ok <- Anubis.Client.await_ready(client, timeout: left.()),
         {:ok, tools} <- list_tools(client, left, nil, []) do
      {:ok, tools, Anubis.Client.get_server_info(client, timeout: left.()) || %{}}
    else
      {:error, error} -> {:error, describe(error)}
    end
  catch
    :exit, {:timeout, _} -> {:error, "timed out starting after #{timeout} ms"}
    :exit, _reason -> {:error, "server exited while starting"}
  end

  defp list_tools(client, left, cursor, acc) do
    opts = if cursor, do: [timeout: left.(), cursor: cursor], else: [timeout: left.()]

    with {:ok, %{result: result}} <- Anubis.Client.list_tools(client, opts) do
      tools = acc ++ Map.get(result, "tools", [])

      case result["nextCursor"] do
        nil -> {:ok, tools}
        next -> list_tools(client, left, next, tools)
      end
    end
  end

  defp register_elicitation(client, owner) do
    Anubis.Client.register_elicitation_callback(client, fn message, schema ->
      Yach.MCP.Elicitation.handle(owner, message, schema)
    end)
  catch
    :exit, _reason -> :ok
  end

  defp describe(%{__exception__: true} = error), do: Exception.message(error)
  defp describe(error), do: inspect(error)

  defp release(s, entry) do
    Process.demonitor(entry.ref, [:flush])
    arm_idle(%{s | in_flight: List.delete(s.in_flight, entry)})
  end

  defp arm_idle(%{status: :ready, in_flight: [], declaration: %{lifecycle: :lazy}} = s) do
    s = cancel_idle(s)
    ref = make_ref()
    Process.send_after(self(), {:idle, ref}, s.declaration.idle_timeout)
    %{s | idle_ref: ref}
  end

  defp arm_idle(s), do: s

  defp cancel_idle(s), do: %{s | idle_ref: nil}

  defp do_stop(%{client_tree: nil} = s, _reason), do: %{s | status: :stopped}

  defp do_stop(s, reason) do
    reply_waiters(s, {:error, failed(s, "server exited")})
    telemetry(:stop, s, reason)
    %{stop_tree(s) | status: :stopped, waiters: [], idle_ref: nil}
  end

  defp stop_tree(%{client_tree: nil} = s), do: s

  defp stop_tree(s) do
    if s.client_ref, do: Process.demonitor(s.client_ref, [:flush])
    DynamicSupervisor.terminate_child(Yach.MCP.ClientSupervisor, s.client_tree)
    %{s | client: nil, client_ref: nil, client_tree: nil}
  end

  defp waiter(from, budget),
    do: %{from: from, timer: Process.send_after(self(), {:waiter_timeout, from}, budget)}

  defp reply_waiters(s, reply) do
    Enum.each(s.waiters, fn waiter ->
      Process.cancel_timer(waiter.timer)
      GenServer.reply(waiter.from, reply)
    end)
  end

  defp failed(s, message), do: %Failed{name: s.declaration.id, reason: message}

  defp telemetry(event, s, reason) do
    :telemetry.execute([:yach, :mcp, :server, event], %{}, %{
      scope_key: s.scope_key,
      server_id: s.declaration.id,
      reason: reason
    })
  end
end
