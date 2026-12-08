defmodule Yach.MCP.Server do
  @moduledoc """
  Owns the Anubis client of one declared MCP server in one scope.

  Clients start on demand: `ensure_ready/3` from `:stopped` or `:failed`
  resolves environment references, starts an `Anubis.Client` tree under
  `Yach.MCP.ClientSupervisor`, waits for the handshake and the tool list in a
  task, hands the catalog to `Catalog.put_catalog/5` and replies to
  every caller that arrived while it was `:starting`. Calls themselves run
  in the caller; the owner only tracks
  in-flight callers (`checkout/2`, `checkin/1`) and stops a lazy client once
  the last one leaves and `idle_timeout` passes.

  The owner monitors the client GenServer, not the Anubis tree: Anubis
  restarts a crashed transport on its own, so on `:DOWN` the owner tears the
  whole tree down and becomes `:stopped`, and the next call starts fresh.
  Resolved secrets only exist while the client is being started; this state
  keeps the declaration with its `{:env, name}` references.

  Starting has two phases so the owner never blocks on the network: a task
  resolves the transport and, for an http server that uses OAuth
  (`Yach.MCP.OAuth.resource_of/1`), fetches an access token and adds it as a
  bearer header; the owner then starts the client and the boot task. A
  handshake refused with a token is retried once with that token rejected
  (forcing a refresh); otherwise the owner becomes `:needs_auth` and records the
  challenge with `Yach.MCP.OAuth.challenged/2`. A declaration with its own
  `authorization` header never uses OAuth; a refusal then fails the start.
  `auth_failed/3` handles a refusal in the middle of a call. Only the token's
  fingerprint is kept in state.

  The client name sent to the server is `yach-<id>-<scope hash>`: Anubis keys
  a named, private ETS table on it, so two clients sharing a name cannot run
  at the same time.
  """
  use GenServer

  alias Yach.Error.Tool.Failed
  alias Yach.MCP.Catalog
  alias Yach.MCP.Config
  alias Yach.MCP.Elicitation
  alias Yach.MCP.OAuth
  alias Yach.MCP.Stdio

  @type status :: :stopped | :starting | :ready | :failed | :needs_auth

  @rejected_header "server rejected the configured authorization header"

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
  caller is in flight or the server is `:keep_alive`, so a finishing probe
  never cuts off a real call or an always-on server.
  """
  @spec stop(GenServer.name(), atom()) :: :ok
  def stop(server, reason), do: GenServer.call(server, {:stop, reason})

  @doc """
  Switches the owner to `lifecycle`. `:keep_alive` cancels the idle stop;
  `:lazy` arms it when the client is ready and idle.
  """
  @spec set_lifecycle(GenServer.name(), :lazy | :keep_alive) :: :ok
  def set_lifecycle(server, lifecycle), do: GenServer.call(server, {:set_lifecycle, lifecycle})

  @doc """
  Reports that a call on `client` was refused with `challenge`. A 401 after a
  token was sent stops the client and replies `:retry`: the next start
  refreshes the token. A challenge for a client that is no longer current also
  replies `:retry`, as someone else already restarted it. Anything else ends in
  `{:needs_auth, message}` with no retry.
  """
  @spec auth_failed(GenServer.name(), pid(), Anubis.Client.Authorization.Challenge.t()) ::
          :retry | {:needs_auth, String.t()}
  def auth_failed(server, client, challenge),
    do: GenServer.call(server, {:auth_failed, client, challenge})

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
       idle_ref: nil,
       prep_ref: nil,
       deadline: nil,
       resource: nil,
       token_fp: nil,
       reject_fp: nil,
       auth_retried: false
     }}
  end

  @impl true
  def handle_call({:ensure_ready, _budget, _reason}, _from, %{status: :ready} = s),
    do: {:reply, {:ok, s.client}, s}

  def handle_call({:ensure_ready, budget, _reason}, from, %{status: :starting} = s),
    do: {:noreply, %{s | waiters: [waiter(from, budget) | s.waiters]}}

  def handle_call({:ensure_ready, budget, reason}, from, s) do
    telemetry(:start, s, reason)
    deadline = now() + min(s.declaration.start_timeout, budget)
    {:noreply, prepare(%{s | waiters: [waiter(from, budget)], deadline: deadline})}
  end

  def handle_call({:auth_failed, client, challenge}, _from, %{client: client} = s) do
    cond do
      is_nil(s.resource) ->
        message = @rejected_header
        {:reply, {:needs_auth, message}, %{do_stop(s, :auth) | status: :failed, reason: message}}

      challenge.status == 401 and not is_nil(s.token_fp) ->
        {:reply, :retry, %{do_stop(s, :auth) | reject_fp: s.token_fp}}

      true ->
        s = needs_auth(do_stop(s, :auth), challenge)
        {:reply, {:needs_auth, sign_in_message(s)}, s}
    end
  end

  def handle_call({:auth_failed, _stale, _challenge}, _from, s), do: {:reply, :retry, s}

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

  def handle_call({:stop, :probe}, _from, %{declaration: %{lifecycle: :keep_alive}} = s),
    do: {:reply, :ok, s}

  def handle_call({:stop, reason}, _from, s), do: {:reply, :ok, do_stop(s, reason)}

  def handle_call({:set_lifecycle, lifecycle}, _from, s) do
    s = put_in(s.declaration.lifecycle, lifecycle)
    {:reply, :ok, if(lifecycle == :keep_alive, do: cancel_idle(s), else: arm_idle(s))}
  end

  def handle_call(:status, _from, s),
    do: {:reply, %{status: s.status, reason: s.reason, in_flight: length(s.in_flight)}, s}

  def handle_call(:elicit, _from, %{in_flight: [oldest | rest]} = s),
    do: {:reply, {:ok, oldest.context, rest != []}, s}

  def handle_call(:elicit, _from, s), do: {:reply, :none, s}

  @impl true
  def handle_info({:booted, client, {:ok, tools, info}}, %{client: client} = s) do
    Catalog.put_catalog(s.scope_key, s.declaration.id, tools, info, s.declaration.digest)
    register_elicitation(client, name(s.scope_key, s.declaration.id))
    reply_waiters(s, {:ok, client})
    {:noreply, arm_idle(%{s | status: :ready, waiters: [], auth_retried: false, reject_fp: nil})}
  end

  def handle_info({:booted, client, {:error, {:auth, challenge}}}, %{client: client} = s) do
    s = stop_tree(s)

    cond do
      is_nil(s.resource) ->
        {:noreply, fail(s, @rejected_header)}

      s.token_fp && challenge.status == 401 && not s.auth_retried ->
        {:noreply, prepare(%{s | reject_fp: s.token_fp, auth_retried: true})}

      true ->
        s = needs_auth(s, challenge)
        reply_waiters(s, {:error, failed(s, sign_in_message(s))})
        {:noreply, %{s | waiters: []}}
    end
  end

  def handle_info({:booted, client, {:error, message}}, %{client: client} = s) do
    reply_waiters(s, {:error, failed(s, message)})
    s = stop_tree(%{s | waiters: []})
    {:noreply, %{s | status: :failed, reason: message}}
  end

  def handle_info({:booted, _stale, _result}, s), do: {:noreply, s}

  def handle_info({:prepared, ref, {:ok, transport, auth}}, %{prep_ref: ref} = s) do
    s = %{s | prep_ref: nil, resource: auth.resource, token_fp: auth.fp}

    case start_client(s, transport) do
      {:ok, tree, client} ->
        owner = self()
        timeout = max(s.deadline - now(), 1)
        Task.start(fn -> send(owner, {:booted, client, await_and_list(client, timeout)}) end)

        {:noreply, %{s | client: client, client_ref: Process.monitor(client), client_tree: tree}}

      {:error, message} ->
        {:noreply, fail(s, message)}
    end
  end

  def handle_info({:prepared, ref, {:error, message}}, %{prep_ref: ref} = s),
    do: {:noreply, fail(%{s | prep_ref: nil}, message)}

  def handle_info({:prepared, _stale, _result}, s), do: {:noreply, s}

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

  @impl true
  def format_status(status), do: Map.replace(status, :message, :redacted)

  defp prepare(s) do
    ref = make_ref()
    owner = self()
    %{declaration: declaration, reject_fp: reject} = s

    Task.start(fn ->
      result =
        try do
          prepare_transport(declaration, reject)
        catch
          _kind, _reason -> {:error, "could not prepare the server"}
        end

      send(owner, {:prepared, ref, result})
    end)

    %{s | status: :starting, reason: nil, prep_ref: ref}
  end

  defp prepare_transport(declaration, reject) do
    with {:ok, transport} <- resolve_transport(declaration.transport) do
      authorize(transport, declaration, reject)
    end
  end

  defp authorize(transport, declaration, reject) do
    case OAuth.resource_of(declaration) do
      :none -> {:ok, transport, %{resource: nil, fp: nil}}
      {:ok, resource} -> with_token(transport, resource, reject)
      {:error, message} -> {:error, message}
    end
  end

  defp with_token(transport, resource, reject) do
    case OAuth.access_token(resource, reject: reject) do
      {:ok, token, fp} -> {:ok, bearer(transport, token), %{resource: resource, fp: fp}}
      :signed_out -> {:ok, transport, %{resource: resource, fp: nil}}
      {:error, message} -> {:error, message}
    end
  end

  defp bearer({:streamable_http, opts}, token),
    do:
      {:streamable_http,
       Keyword.update!(opts, :headers, &Map.put(&1, "authorization", "Bearer " <> token))}

  defp start_client(%{declaration: declaration, scope_key: key}, transport) do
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

  defp resolve_transport({:stdio, stdio}) do
    with {:ok, args} <- resolve_all(stdio.args),
         {:ok, env} <- resolve_all(stdio.env) do
      opts = [command: stdio.command, args: args, env: Map.new(env), cwd: stdio.cwd]

      with {:ok, opts} <-
             Stdio.redirect_stderr(opts, Path.expand("~/.yach/logs/mcp.log")) do
        {:ok, {:stdio, opts}}
      end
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
      {:error, %Anubis.MCP.Error{data: %{original_reason: {:authorization_required, challenge}}}} ->
        {:error, {:auth, challenge}}

      {:error, error} ->
        {:error, describe(error)}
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
      Elicitation.handle(owner, message, schema)
    end)
  catch
    :exit, _reason -> :ok
  end

  defp describe(error), do: error.message || inspect(error.reason)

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

  defp fail(s, message) do
    reply_waiters(s, {:error, failed(s, message)})
    %{s | status: :failed, reason: message, waiters: []}
  end

  defp needs_auth(s, challenge) do
    OAuth.challenged(s.resource, challenge)
    %{s | status: :needs_auth, reason: "sign-in required", auth_retried: false}
  end

  defp sign_in_message(s), do: "sign-in required, run /mcp login #{s.declaration.id}"

  defp now, do: System.monotonic_time(:millisecond)

  defp do_stop(%{client_tree: nil} = s, _reason) do
    reply_waiters(s, {:error, failed(s, "server exited")})
    %{s | status: :stopped, waiters: [], prep_ref: nil}
  end

  defp do_stop(s, reason) do
    reply_waiters(s, {:error, failed(s, "server exited")})
    telemetry(:stop, s, reason)
    %{stop_tree(s) | status: :stopped, waiters: [], idle_ref: nil, prep_ref: nil}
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
