defmodule Yach.Session.Server do
  @moduledoc "Stateful session process that loads persisted history and repairs interrupted tools."
  use GenStateMachine, callback_mode: [:state_functions, :state_enter]

  alias Sycophant.Serializable.Decoder
  alias Yach.A2A.Directory
  alias Yach.Auth.ApiKey
  alias Yach.Auth.ChatGPT
  alias Yach.Auth.Claude
  alias Yach.Event
  alias Yach.MCP.Catalog
  alias Yach.MCP.Proxy
  alias Yach.Panel
  alias Yach.Permissions.Mode
  alias Yach.Plugin.Payload
  alias Yach.PortableHooks
  alias Yach.Prompt.Images
  alias Yach.Session.Compaction
  alias Yach.Session.History
  alias Yach.Session.Keepalive
  alias Yach.Session.Progress
  alias Yach.Session.PubSub
  alias Yach.Session.Registry
  alias Yach.Store
  alias Yach.Todo
  alias Yach.Tool.Output
  alias Yach.Tools.Jobs

  require Logger

  defmodule Data do
    @moduledoc "The `gen_statem` data of one session server."
    # The GenStateMachine state of one session lives in a single flat struct on
    # purpose: every handler matches it directly, so grouping the fields would
    # add indirection without removing any state.
    # credo:disable-for-next-line Credo.Check.Warning.StructFieldAmount
    defstruct [
      :session,
      :history,
      :tasks,
      :request_ref,
      :request_pid,
      :stream_ref,
      :turn_id,
      :turn_started_at,
      :started_at,
      :compaction,
      :compact_request,
      overflow_retried?: false,
      retries: 0,
      steps: 0,
      tool_timeout: 300_000,
      command_timeout: 60_000,
      pending: %{},
      commands: %{},
      skills: [],
      clients: [],
      requests: %{},
      widgets: %{},
      segments: %{},
      vcs: nil,
      vcs_task: nil,
      todo: Yach.Todo.new(),
      todo_saved: Yach.Todo.new(),
      panels: [],
      hidden_panels: [],
      panel_runs: %{},
      panel_interval_ms: nil,
      listeners: [],
      prepared: %{},
      permissions: %{},
      nested: %{},
      nested_audit: %{},
      nested_seq: 0,
      jobs: %{},
      keepalive: nil,
      keepalive_until: nil,
      notices: [],
      images: [],
      stamps: %{},
      queue: :queue.new(),
      portable: nil,
      gate: nil,
      gated: %{},
      hook_context: [],
      stop_hooks: 0,
      batch: [],
      progress: [],
      halt: nil,
      turn_error: nil
    ]

    @type t :: %__MODULE__{}
  end

  @queue_limit 8
  @stop_hook_limit 8
  @segment_colors Yach.UI.colors()
  @segment_max 40
  @vcs_interval 3_000
  @vcs_priority 95
  @jobs_priority 90
  @cache_priority 65

  @typep event :: :enter | :gen_statem.event_type()

  @typep state_result ::
           GenStateMachine.state_enter_result(Data.t())
           | GenStateMachine.event_handler_result(Data.t())

  @doc "Starts the server for `:session`, registered under its session id."
  @spec start_link(keyword()) :: GenStateMachine.on_start()
  def start_link(opts) do
    session = Keyword.fetch!(opts, :session)
    GenStateMachine.start_link(__MODULE__, opts, name: Registry.via({:server, session.id}))
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    {:ok, session} = opts |> Keyword.fetch!(:session) |> Map.fetch!(:id) |> Store.fetch_session()
    session = snapshot_memory(session)
    history = History.load(session.head_message_id)
    orphans = History.orphaned_tool_calls(history)
    todo = Todo.from_history(history)
    panels = if session.parent_session_id, do: [], else: restore_panels(session.id)
    {notices, queue} = restore_pending(session.pending)

    data =
      struct!(
        Data,
        [
          session: session,
          history: history,
          tasks: Registry.whereis({:tasks, session.id}),
          todo: todo,
          todo_saved: todo,
          panels: panels,
          widgets: Enum.reduce(panels, todo_widget(%{}, todo), &panel_widget(&2, &1)),
          notices: notices,
          queue: queue,
          started_at: System.monotonic_time(),
          tool_timeout: Yach.Settings.get("tools.timeout"),
          portable: PortableHooks.load(session.cwd)
        ] ++ Keyword.take(opts, [:tool_timeout, :command_timeout, :panel_interval_ms])
      )

    data = Enum.reduce(orphans, data, &persist(&2, interrupted_result(&1)))
    held = Enum.map(data.notices, &%{message: &1})

    data =
      Enum.reduce(
        History.orphaned_jobs(data.history ++ held),
        data,
        &persist(&2, interrupted_notice(&1))
      )

    own = Enum.filter(data.history, &(&1.session_id == session.id))

    data =
      session
      |> stopped_orphans(History.orphaned_agents(own ++ held))
      |> Enum.reduce(data, &persist(&2, agent_interrupted(&1)))

    if session.parent_session_id, do: announce_member(session)

    :telemetry.execute(
      [:yach, :session, :start],
      %{system_time: System.system_time()},
      %{
        session_id: session.id,
        model: session.model,
        recovered: history != [],
        repaired_orphans: length(orphans)
      }
    )

    # Plugin reload and install are root-only work; every session still needs
    # its own project's MCP config loaded before it can use those servers.
    # `Yach.Plugins.reload/1` already reloads the A2A agents for the root.
    if is_nil(session.parent_session_id),
      do: reload_plugins(session.cwd),
      else: Directory.reload(session.cwd)

    Catalog.reload(session.cwd)
    Yach.Plugins.subscribe(session.cwd)
    data = data |> sync_plugin_panels() |> refresh_listeners()

    # Restore never prompts: a resumed session may have no client yet.
    {data, panel_actions} =
      Enum.reduce(data.panels, {data, []}, fn panel, {data, actions} ->
        {data, more} = schedule_source(data, panel, false)
        {data, actions ++ more}
      end)

    broadcast(data, :session_started, %{
      recovered: history != [],
      repaired_orphans: length(orphans)
    })

    source = if history == [], do: "startup", else: "resume"

    cond do
      is_nil(session.parent_session_id) ->
        fire(data, "SessionStart", %{"source" => source}, source)

      history == [] ->
        fire(data, "SubagentStart", %{}, session.agent)

      true ->
        :ok
    end

    # Restored notices and prompts run as they would have without the restart.
    {:ok, :idle, data,
     [
       {{:timeout, :vcs}, @vcs_interval, :vcs_poll},
       {:next_event, :internal, :drain_queue} | panel_actions
     ]}
  end

  @impl true
  def terminate(reason, _state, data) do
    :telemetry.execute(
      [:yach, :session, :stop],
      %{duration: System.monotonic_time() - data.started_at},
      %{session_id: data.session.id, reason: reason}
    )
  end

  @doc "Handles events while no model request is in flight."
  @spec idle(event(), term(), Data.t()) :: state_result()
  def idle(:enter, _old_state, data) do
    {:keep_state, status(data, :idle),
     [{{:timeout, :vcs}, 0, :vcs_poll} | idle_expiry(data.session)]}
  end

  def idle({:call, from}, {:prompt, text}, data),
    do: data |> start_turn() |> submit({nil, text}, [{:reply, from, :ok}])

  def idle({:call, from}, {:compact, instructions}, data) do
    case start_compaction(data, :manual, :idle, instructions) do
      {:ok, data} ->
        {:next_state, :compacting, data, [{:reply, from, :ok}]}

      :noop ->
        error = %Yach.Error.Invalid.NothingToCompact{session_id: data.session.id}
        {:keep_state, data, [{:reply, from, {:error, error}}]}
    end
  end

  def idle({:call, from}, :cancel, data) do
    cancel_descendants(data)
    {:keep_state, data, [{:reply, from, :ok}]}
  end

  def idle(:internal, {:turn_finished, outcome}, data) do
    head = List.last(data.history)

    broadcast(data, :turn_finished, %{
      turn_id: data.turn_id,
      outcome: outcome,
      head_message_id: head && head.id
    })

    notify(data, "turn_finished", turn_payload(data, outcome))

    if outcome == :error and data.turn_error do
      fire(data, "StopFailure", stop_failure(data), data.turn_error["error"])
    end

    :telemetry.execute(
      [:yach, :turn, :stop],
      %{duration: System.monotonic_time() - data.turn_started_at},
      %{session_id: data.session.id, turn_id: data.turn_id, outcome: outcome}
    )

    data = %{
      data
      | turn_id: nil,
        turn_started_at: nil,
        overflow_retried?: false,
        retries: 0,
        request_ref: nil,
        request_pid: nil,
        pending: Map.filter(data.pending, fn {_, {call, _}} -> job_nested?(data, call.id) end),
        prepared: Map.filter(data.prepared, fn {id, _} -> job_nested?(data, id) end),
        images: [],
        stamps: %{},
        stop_hooks: 0,
        batch: [],
        progress: [],
        halt: nil,
        turn_error: nil,
        compact_request: nil
    }

    drain_queue(data)
  end

  def idle(:internal, :drain_queue, data), do: drain_queue(data)

  def idle(:info, :drain_notices, data), do: drain_queue(data)

  # A running job's notice wakes the agent, which then re-arms.
  def idle(:state_timeout, :idle_expired, %{jobs: jobs} = data) when map_size(jobs) > 0,
    do: {:keep_state, data}

  def idle(:state_timeout, :idle_expired, %{session: session} = data) do
    case Registry.whereis({:team, session.team_id}) do
      nil -> :ok
      team -> GenServer.cast(team, {:idle_expired, session.id})
    end

    {:keep_state, data}
  end

  def idle({:timeout, :keepalive}, :ping, data), do: {:keep_state, start_ping(data)}

  def idle(:info, {:keepalive_chunk, ref}, %{keepalive: %{stream_ref: ref}} = data),
    do: ping_succeeded(data)

  def idle(:info, {ref, result}, %{keepalive: %{ref: ref}} = data) do
    case result do
      {:ok, _message} -> ping_succeeded(data)
      _failed -> {:keep_state, ping_failed(data)}
    end
  end

  def idle(:info, {:DOWN, ref, :process, _pid, _reason}, %{keepalive: %{ref: ref}} = data),
    do: {:keep_state, ping_failed(data)}

  def idle(event, content, data), do: handle_common(:idle, event, content, data)

  defp idle_expiry(%{parent_session_id: nil}), do: []
  defp idle_expiry(session), do: [{:state_timeout, idle_timeout(session), :idle_expired}]

  defp idle_timeout(%{agent_config: config}) do
    limit = Yach.Team.limits().idle_timeout
    min(config["idle_timeout"] || limit, limit)
  end

  defp drain_queue(data) do
    if Enum.any?(data.notices, &(get_in(&1.metadata, ["agent_message", "channel"]) != true)) do
      data |> start_runtime_turn() |> next_request()
    else
      case :queue.out(data.queue) do
        {{:value, {id, text}}, rest} ->
          broadcast(data, :prompt_dequeued, %{prompt_id: id, reason: :started})
          %{data | queue: rest} |> start_turn() |> submit({id, text}, [])

        {:empty, _} ->
          {:keep_state, data}
      end
    end
  end

  @doc "Handles events while a model request streams its response."
  @spec generating(event(), term(), Data.t()) :: state_result()
  def generating(:enter, _old_state, data) do
    {data, actions} = stop_keepalive(data)
    {:keep_state, status(data, :generating), actions}
  end

  def generating(
        :info,
        {:chunk, ref, %Sycophant.StreamChunk{type: :text_delta, data: text}},
        %{stream_ref: ref} = data
      ) do
    broadcast(data, :text_delta, %{text: text})
    {:keep_state, data}
  end

  def generating(
        :info,
        {:chunk, ref, %Sycophant.StreamChunk{type: :reasoning_delta, data: text}},
        %{stream_ref: ref} = data
      ) do
    broadcast(data, :reasoning_delta, %{text: text})
    {:keep_state, data}
  end

  def generating(:info, {:chunk, _ref, %Sycophant.StreamChunk{}}, data), do: {:keep_state, data}

  def generating(:info, {ref, result}, %{gate: %{ref: ref, step: step}} = data) do
    Process.demonitor(ref, [:flush])
    gated(%{data | gate: nil}, step, result)
  end

  def generating(:info, {:DOWN, ref, :process, _pid, reason}, %{gate: %{ref: ref}} = data) do
    error = %Yach.Error.Hook.Failed{hook_id: "portable", reason: inspect(reason)}
    broadcast(data, :error, %{error: error})

    {:next_state, :idle, %{data | gate: nil},
     [{:next_event, :internal, {:turn_finished, :error}}]}
  end

  def generating(
        :info,
        {ref, {:ok, %Sycophant.Message{} = assistant}},
        %{request_ref: ref} = data
      ) do
    Process.demonitor(ref, [:flush])
    data = persist(%{data | request_ref: nil, request_pid: nil, retries: 0}, assistant)
    {data, cache_actions} = touch_cache(data)

    {state, data, actions} =
      case {assistant.tool_calls || [], exhausted?(data)} do
        {[], false} ->
          stop_or_finish(data, assistant)

        {[], true} ->
          {:idle, data, [{:next_event, :internal, {:turn_finished, :budget_exhausted}}]}

        {calls, true} ->
          {data, actions} = fail_tools(data, calls, "budget exhausted")
          {:running_tools, data, actions}

        {calls, false} ->
          {data, actions} = start_tools(data, calls)
          {:running_tools, data, actions}
      end

    {:next_state, state, data, cache_actions ++ actions}
  end

  def generating(:info, {ref, {:error, error}}, %{request_ref: ref} = data) do
    Process.demonitor(ref, [:flush])
    data = %{data | request_ref: nil, request_pid: nil}

    with true <- Compaction.overflow?(error) and not data.overflow_retried?,
         {:ok, data} <-
           start_compaction(%{data | overflow_retried?: true}, :overflow, :request, nil) do
      {:next_state, :compacting, data}
    else
      _ -> retry_or_fail(data, error)
    end
  end

  # The retried request repeats the failed step, so it does not count again.
  def generating({:timeout, :model_retry}, :retry, data),
    do: {:keep_state, request_model(%{data | steps: data.steps - 1})}

  def generating(:info, {:DOWN, ref, :process, _pid, _reason}, %{request_ref: ref} = data) do
    generating(:info, {ref, {:error, request_failed()}}, data)
  end

  def generating({:call, from}, {:prompt, text}, data), do: enqueue(from, text, data)

  def generating({:call, from}, :cancel, %{request_ref: nil} = data) do
    cancel_descendants(data)
    data = kill_gate(data)

    {:next_state, :idle, data,
     [
       {:reply, from, :ok},
       {{:timeout, :model_retry}, :cancel},
       {:next_event, :internal, {:turn_finished, :cancelled}}
     ]}
  end

  def generating({:call, from}, :cancel, data) do
    cancel_descendants(data)
    Task.Supervisor.terminate_child(data.tasks, data.request_pid)
    Process.demonitor(data.request_ref, [:flush])
    data = %{data | request_ref: nil, request_pid: nil}

    {:next_state, :idle, data,
     [{:reply, from, :ok}, {:next_event, :internal, {:turn_finished, :cancelled}}]}
  end

  def generating(event, content, data), do: handle_common(:generating, event, content, data)

  defp retry_or_fail(data, error) do
    attempt = data.retries + 1
    max = Yach.Settings.get("model.retries")

    case attempt <= max && Yach.Provider.retry_delay(error, attempt) do
      delay when is_integer(delay) ->
        broadcast(data, :model_retry, %{error: error, attempt: attempt, max: max, delay: delay})
        {:keep_state, %{data | retries: attempt}, [{{:timeout, :model_retry}, delay, :retry}]}

      _ ->
        broadcast(data, :error, %{error: error})
        data = %{data | turn_error: failure(error)}
        {:next_state, :idle, data, [{:next_event, :internal, {:turn_finished, :error}}]}
    end
  end

  @doc "Handles events while history compaction runs."
  @spec compacting(event(), term(), Data.t()) :: state_result()
  def compacting(:enter, _old_state, data) do
    {data, actions} = stop_keepalive(data)
    {:keep_state, status(data, :compacting), actions}
  end

  def compacting(:info, {ref, result}, %{compaction: %{ref: ref} = compaction} = data) do
    Process.demonitor(ref, [:flush])
    data = %{data | compaction: nil}

    case result do
      {:ok, summary} ->
        %{reason: reason, first_kept_id: first_kept_id, tokens_before: tokens} = compaction
        tasks = Todo.render(data.todo)
        data = persist(data, Compaction.marker(summary, reason, first_kept_id, tokens, tasks))
        compaction_finished(data, compaction, :ok)
        trigger = compact_trigger(reason)
        fire(data, "PostCompact", %{"trigger" => trigger, "compact_summary" => summary}, trigger)
        resume(data, compaction.then)

      {:error, error} ->
        compaction_finished(data, compaction, {:error, error})

        case compaction.reason do
          :auto ->
            resume(data, :request)

          :manual ->
            resume(data, :idle)

          :overflow ->
            {:next_state, :idle, data, [{:next_event, :internal, {:turn_finished, :error}}]}
        end
    end
  end

  def compacting(:info, {:DOWN, ref, :process, _pid, _reason}, %{compaction: %{ref: ref}} = data) do
    compacting(:info, {ref, {:error, request_failed()}}, data)
  end

  def compacting({:call, from}, {:prompt, text}, data), do: enqueue(from, text, data)

  def compacting({:call, from}, :cancel, %{compaction: compaction} = data) do
    cancel_descendants(data)
    Task.Supervisor.terminate_child(data.tasks, compaction.pid)
    Process.demonitor(compaction.ref, [:flush])
    data = %{data | compaction: nil}
    compaction_finished(data, compaction, :cancelled)

    case compaction.then do
      :idle ->
        {:next_state, :idle, data, [{:reply, from, :ok}, {:next_event, :internal, :drain_queue}]}

      :request ->
        {:next_state, :idle, data,
         [{:reply, from, :ok}, {:next_event, :internal, {:turn_finished, :cancelled}}]}
    end
  end

  def compacting(event, content, data), do: handle_common(:compacting, event, content, data)

  @doc "Handles events while tool calls are in flight."
  @spec running_tools(event(), term(), Data.t()) :: state_result()
  def running_tools(:enter, _old_state, data),
    do: {:keep_state, status(data, :running_tools)}

  def running_tools({:call, from}, {:prompt, text}, data), do: enqueue(from, text, data)

  # Calls nested under a background job outlive the turn, so cancel leaves them.
  def running_tools({:call, from}, :cancel, data) do
    cancel_descendants(data)

    {kept, cancelled} =
      Enum.split_with(data.pending, fn {_, {call, _}} -> job_nested?(data, call.id) end)

    {data, actions} =
      Enum.reduce(cancelled, {data, []}, fn {ref, {call, pid}}, {acc, actions} ->
        Task.Supervisor.terminate_child(acc.tasks, pid)
        Process.demonitor(ref, [:flush])
        error = %Yach.Error.Tool.Interrupted{name: call.name}

        acc =
          if Map.has_key?(acc.nested, call.id) do
            reply_nested(acc, call, {:error, error}, nil)
          else
            acc = persist(acc, interrupted_result(call), false)
            broadcast(acc, :message, %{message: List.last(acc.history)})
            acc
          end

        tool_finished(acc, call, {:error, error})
        {acc, [{{:timeout, call.id}, :cancel} | actions]}
      end)

    data = %{
      data
      | pending: Map.new(kept),
        nested_audit: Map.take(data.nested_audit, Map.keys(data.jobs)),
        stamps: %{}
    }

    {:next_state, :idle, data,
     [{:reply, from, :ok}, {:next_event, :internal, {:turn_finished, :cancelled}} | actions]}
  end

  def running_tools(event, content, data), do: handle_common(:running_tools, event, content, data)

  defp start_turn(data) do
    turn_id = Ecto.UUID.generate()

    data = %{
      data
      | turn_id: turn_id,
        turn_started_at: System.monotonic_time(),
        steps: 0,
        portable: PortableHooks.load(data.session.cwd)
    }

    broadcast(data, :turn_started, %{turn_id: turn_id})
    # Held notices go first, so the prompt stays the last user message, and
    # after :turn_started, so the team counts their hops in this turn.
    data = data |> flush_hook_context() |> flush_notices()

    :telemetry.execute(
      [:yach, :turn, :start],
      %{system_time: System.system_time()},
      %{session_id: data.session.id, turn_id: turn_id}
    )

    data
  end

  # A turn the user did not prompt, started to deliver held job notices.
  defp start_runtime_turn(data) do
    turn_id = Ecto.UUID.generate()
    data = %{data | turn_id: turn_id, turn_started_at: System.monotonic_time(), steps: 0}
    broadcast(data, :turn_started, %{turn_id: turn_id})

    :telemetry.execute(
      [:yach, :turn, :start],
      %{system_time: System.system_time()},
      %{session_id: data.session.id, turn_id: turn_id}
    )

    data
  end

  # Oldest first, one at a time, so each row leaves the persisted pending
  # state in the same transaction that writes it.
  defp flush_notices(%{notices: []} = data), do: data

  defp flush_notices(data) do
    {oldest, rest} = List.pop_at(data.notices, -1)
    %{data | notices: rest} |> persist(oldest) |> flush_notices()
  end

  # Prompts queued during the turn steer it: they join the history before
  # the next model request instead of waiting for the turn to end.
  defp flush_queue(data) do
    case :queue.out(data.queue) do
      {{:value, {id, text}}, rest} ->
        broadcast(data, :prompt_dequeued, %{prompt_id: id, reason: :started})
        {contexts, gated} = Map.pop(data.gated, id, [])

        %{data | queue: rest, gated: gated}
        |> persist_prompt(text)
        |> persist_contexts(contexts)
        |> flush_queue()

      {:empty, _} ->
        data
    end
  end

  # Everything that must reach the model before its next request: images read
  # by tools first, right after the tool results, then hook context and held
  # notices, so the latest prompt stays the last user message.
  defp flush_pending(data) do
    data
    |> flush_images()
    |> flush_hook_context()
    |> flush_notices()
    |> flush_queue()
  end

  defp flush_hook_context(%{hook_context: []} = data), do: data

  defp flush_hook_context(data),
    do: persist_contexts(%{data | hook_context: []}, data.hook_context)

  defp persist_contexts(data, []), do: data

  defp persist_contexts(data, contexts) do
    message = Sycophant.Message.user(Enum.join(contexts, "\n\n"))
    persist(data, %{message | metadata: %{"hook_context" => true}})
  end

  defp flush_images(%{images: []} = data), do: data

  defp flush_images(data) do
    {oldest, rest} = List.pop_at(data.images, -1)
    %{data | images: rest} |> persist(oldest) |> flush_images()
  end

  defp persist_prompt(data, text) do
    armed = data.skills
    images = Images.attached(text, data.session.cwd)
    data = persist(%{data | skills: []}, Yach.Prompt.user(text, armed, images), false)

    for skill <- armed, do: skill_loaded(data, skill.name, skill.path, :user)

    broadcast(data, :message, %{message: List.last(data.history)})
    data
  end

  # Held notices (newest first) and queued prompts, saved so a restart
  # delivers them instead of losing them.
  defp pending(data) do
    %{
      "notices" => Enum.map(data.notices, &Sycophant.Serializable.to_map/1),
      "queue" => for({id, text} <- :queue.to_list(data.queue), do: %{"id" => id, "text" => text})
    }
  end

  defp save_pending(data) do
    :ok = Store.put_pending(data.session.id, pending(data))
    data
  end

  defp restore_pending(pending) do
    pending = pending || %{}
    notices = Enum.map(pending["notices"] || [], &Decoder.from_map/1)
    queue = for %{"id" => id, "text" => text} <- pending["queue"] || [], do: {id, text}
    {notices, :queue.from_list(queue)}
  end

  defp next_request(data, actions \\ []) do
    case gate_queue(data, :next) do
      {:gated, data} -> {:next_state, :generating, data, actions}
      :ok -> request_or_compact(data, actions)
    end
  end

  defp request_or_compact(data, actions) do
    data = flush_pending(data)

    {due?, summary} =
      case data.compact_request do
        {:requested, summary} -> {true, summary}
        nil -> {Compaction.due?(data.history, data.session.model), nil}
      end

    data = %{data | compact_request: nil}

    with true <- due?,
         {:ok, data} <- start_compaction(data, :auto, :request, nil, summary) do
      {:next_state, :compacting, data, actions}
    else
      _ -> {:next_state, :generating, request_model(data), actions}
    end
  end

  defp resume(data, :request) do
    case gate_queue(data, :resume) do
      {:gated, data} -> {:next_state, :generating, data}
      :ok -> {:next_state, :generating, data |> flush_pending() |> request_model()}
    end
  end

  defp resume(data, :idle),
    do: {:next_state, :idle, data, [{:next_event, :internal, :drain_queue}]}

  # A non-nil `summary` is the model's own, from the compact tool, and skips the
  # summary request.
  defp start_compaction(data, reason, then, instructions, summary \\ nil) do
    view = Compaction.model_view(data.history)

    case Compaction.plan(view) do
      :noop ->
        :noop

      {:ok, first_kept_id} ->
        %{id: session_id, model: model, cwd: cwd} = session = data.session
        tokens_before = Compaction.context_size(data.history, model)

        context =
          Map.merge(hook_context(data), %{
            session_id: session_id,
            cwd: cwd,
            model: model,
            server: self(),
            source: "core"
          })

        payload = Payload.compact_payload(reason, model, view, first_kept_id, instructions)
        broadcast(data, :compaction_started, %{reason: reason})

        task =
          Task.Supervisor.async_nolink(data.tasks, fn ->
            run_compaction(session, view, reason, payload, context, summary)
          end)

        compaction = %{
          ref: task.ref,
          pid: task.pid,
          reason: reason,
          then: then,
          tokens_before: tokens_before,
          first_kept_id: first_kept_id
        }

        {:ok, %{data | compaction: compaction}}
    end
  end

  defp run_compaction(session, view, reason, payload, context, summary) do
    metadata = %{session_id: context.session_id, model: context.model, reason: reason}

    :telemetry.span([:yach, :compaction], metadata, fn ->
      result = summarize(session, view, reason, payload, context, summary)
      {result, Map.put(metadata, :outcome, elem(result, 0))}
    end)
  end

  defp summarize(session, view, reason, payload, context, summary) do
    with {:ok, snapshot} <- Yach.Plugins.snapshot(context.cwd),
         :ok <- pre_compact(reason, payload, context),
         {:ok, %{summary: nil, instructions: instructions}} <-
           Yach.Hooks.before_compact(snapshot, payload, context),
         nil <- summary,
         {rows, instruction} = Compaction.request(view, reason, instructions),
         {:ok, %Sycophant.Message{content: text}} when is_binary(text) and text != "" <-
           prepare_request(
             session,
             rows,
             context.model,
             fn _chunk -> :ok end,
             context,
             kind: :compaction,
             extra: [instruction]
           ) do
      {:ok, text}
    else
      {:ok, %{summary: summary}} when is_binary(summary) -> {:ok, summary}
      summary when is_binary(summary) -> {:ok, summary}
      {:ok, %Sycophant.Message{}} -> {:error, empty_summary()}
      {:error, _error} = error -> error
    end
  end

  defp compaction_finished(data, compaction, outcome) do
    broadcast(data, :compaction_finished, %{
      reason: compaction.reason,
      outcome: outcome,
      tokens_before: compaction.tokens_before
    })
  end

  defp interrupted_result(call) do
    result = Sycophant.Message.tool_result(call, "interrupted")
    %{result | metadata: Map.put(result.metadata, "status", "interrupted")}
  end

  defp interrupted_notice(id) do
    %{
      Sycophant.Message.user(
        "[job #{id} interrupted: the session restarted while it was running]"
      )
      | metadata: %{"job" => %{"id" => id, "kind" => "unknown", "status" => "interrupted"}}
    }
  end

  # Only the session's own spawns count: stamps inherited by a fork belong to
  # another session, possibly another team. A server restart restarts only
  # its own subtree, so agents still running will report and are not
  # interrupted.
  defp stopped_orphans(_session, []), do: []

  defp stopped_orphans(session, handles) do
    ids =
      for row <- Store.list_team(session.team_id), row.handle, into: %{}, do: {row.handle, row.id}

    Enum.reject(handles, &Registry.whereis({:server, Map.fetch!(ids, &1)}))
  end

  defp agent_interrupted(handle) do
    meta = %{"agent_result" => %{"handle" => handle, "status" => "interrupted"}}

    %{
      Sycophant.Message.user("[#{handle} interrupted: resume it from /agents]")
      | metadata: meta
    }
  end

  # A cast, since the team's init calls this server. Without a running team
  # the next team start finds this session itself.
  defp announce_member(%{id: id, team_id: team_id}) do
    case Registry.whereis({:team, team_id}) do
      nil -> :ok
      team -> GenServer.cast(team, {:member_started, id})
    end
  end

  defp enqueue(from, text, data) do
    if :queue.len(data.queue) >= @queue_limit do
      busy = %Yach.Error.Invalid.SessionBusy{session_id: data.session.id}
      {:keep_state, data, [{:reply, from, {:error, busy}}]}
    else
      id = Ecto.UUID.generate()
      broadcast(data, :prompt_queued, %{prompt_id: id, text: text})

      {:keep_state, save_pending(%{data | queue: :queue.in({id, text}, data.queue)}),
       [{:reply, from, {:queued, id}}]}
    end
  end

  defp handle_common(_state, {:call, from}, {:compact, _instructions}, data) do
    error = %Yach.Error.Invalid.SessionBusy{session_id: data.session.id}
    {:keep_state, data, [{:reply, from, {:error, error}}]}
  end

  defp handle_common(state, {:call, from}, :status, data) do
    {:keep_state, data, [{:reply, from, state}]}
  end

  defp handle_common(_state, {:call, from}, :history, data) do
    {:keep_state, data, [{:reply, from, data.history}]}
  end

  defp handle_common(_state, {:call, from}, :segments, data) do
    {:keep_state, data, [{:reply, from, data.segments}]}
  end

  defp handle_common(_state, {:call, from}, :widgets, data) do
    {:keep_state, data, [{:reply, from, data.widgets}]}
  end

  defp handle_common(_state, {:call, from}, :panels, data) do
    {:keep_state, data, [{:reply, from, data.panels}]}
  end

  defp handle_common(_state, {:call, from}, {:activate_panel, name}, data) do
    {data, reply, actions} =
      panel_action(data, %{"action" => "activate", "name" => name}, "operator")

    {:keep_state, data, [{:reply, from, reply} | actions]}
  end

  defp handle_common(_state, {:call, from}, {:deactivate_panel, name}, data) do
    {data, reply, actions} =
      panel_action(data, %{"action" => "deactivate", "name" => name}, "operator")

    {:keep_state, data, [{:reply, from, reply} | actions]}
  end

  defp handle_common(_state, {:call, from}, {:panel, args, by}, data) do
    {data, reply, actions} = panel_action(data, args, by)
    {:keep_state, data, [{:reply, from, reply} | actions]}
  end

  defp handle_common(_state, {:call, from}, {:run_panel_action, name, action}, data) do
    {data, reply, actions} = run_action(data, name, action)
    {:keep_state, data, [{:reply, from, reply} | actions]}
  end

  # An in-flight source run schedules the next tick when it finishes.
  defp handle_common(_state, {:timeout, {:panel, name}}, :tick, data) do
    with {:ok, %{"structure" => %{"source" => source}} = panel} <- find_panel(data, name),
         false <- Enum.any?(data.panel_runs, &match?({_ref, %{name: ^name, kind: :source}}, &1)),
         call = Panel.source_call(panel["structure"]),
         {:granted, data} <- ensure_grant(data, panel, :source, call, false) do
      timeout = min(source["interval"] * 1_000, data.tool_timeout)
      {data, actions} = start_panel_run(data, name, :source, call, timeout)
      {:keep_state, data, actions}
    else
      {:denied, data} -> {:keep_state, data}
      _missing_or_running -> {:keep_state, data}
    end
  end

  defp handle_common(_state, {:timeout, {:panel_run, ref}}, :kill, %{panel_runs: runs} = data)
       when is_map_key(runs, ref) do
    Task.Supervisor.terminate_child(data.tasks, runs[ref].pid)
    Process.demonitor(ref, [:flush])
    finish_panel_run(data, ref, {:error, "timed out"})
  end

  # The answer counts only for the request that is still pending, and only
  # while the visible structure still defines the call as its source.
  defp handle_common(_state, :info, {:panel_approval, name, :source, ref, answer}, data) do
    case find_panel(data, name) do
      {:ok, %{"source_status" => "awaiting approval", "approval_ref" => ^ref} = panel} ->
        call = Panel.source_call(panel["structure"])
        panel = Map.drop(panel, ["approval_ref", "approval_pid"])

        if answer == {:ok, ["Approve"]} and defined?(data.session.cwd, name, :source, call) do
          :ok = Yach.Panels.grant(data.session.cwd, name, "source", call)
          data = put_panel(data, Map.put(panel, "source_status", nil))
          {:keep_state, data, [{{:timeout, {:panel, name}}, 0, :tick}]}
        else
          {:keep_state, put_panel(data, Map.put(panel, "source_status", "not approved"))}
        end

      _stale ->
        {:keep_state, data}
    end
  end

  # Same checks as for a source; an approved action runs once, at once.
  defp handle_common(
         _state,
         :info,
         {:panel_approval, name, {:action, action} = kind, ref, answer},
         data
       ) do
    case find_panel(data, name) do
      {:ok, %{"action_ref" => ^ref} = panel} ->
        {:ok, call} = action_call(panel["structure"], action)
        data = put_panel(data, Map.drop(panel, ["action_ref", "action_pid"]))

        if answer == {:ok, ["Approve"]} and defined?(data.session.cwd, name, kind, call) do
          :ok = Yach.Panels.grant(data.session.cwd, name, "action", call)
          {data, actions} = start_panel_run(data, name, kind, call, data.tool_timeout)
          {:keep_state, data, actions}
        else
          {:keep_state, data}
        end

      _stale ->
        {:keep_state, data}
    end
  end

  defp handle_common(_state, {:call, from}, :vcs, data) do
    {:keep_state, data, [{:reply, from, data.vcs}]}
  end

  defp handle_common(_state, {:timeout, :vcs}, :vcs_poll, data) do
    data = poll_vcs(data)
    {:keep_state, data, [{{:timeout, :vcs}, @vcs_interval, :vcs_poll}]}
  end

  defp handle_common(_state, :info, {ref, %Yach.VCS{} = vcs}, %{vcs_task: {ref, _pid}} = data) do
    Process.demonitor(ref, [:flush])
    {:keep_state, apply_vcs(%{data | vcs_task: nil}, vcs)}
  end

  defp handle_common(
         _state,
         :info,
         {:DOWN, ref, :process, _pid, _reason},
         %{vcs_task: {ref, _}} = data
       ),
       do: {:keep_state, %{data | vcs_task: nil}}

  defp handle_common(_state, {:call, from}, {:todo, args}, data) do
    case Todo.apply(data.todo, args) do
      {:ok, todo, text} when todo == data.todo ->
        {:keep_state, data, [{:reply, from, {:ok, text}}]}

      {:ok, todo, text} ->
        widgets = todo_widget(data.widgets, todo)
        lines = widgets[{"core", "todo"}]
        broadcast(data, :ui_widget, %{source: "core", key: "todo", lines: lines})
        {:keep_state, %{data | todo: todo, widgets: widgets}, [{:reply, from, {:ok, text}}]}

      {:error, _message} = error ->
        {:keep_state, data, [{:reply, from, error}]}
    end
  end

  defp handle_common(_state, {:call, from}, {:compact_request, summary}, data) do
    reply = {:ok, "Compaction will run before your next request."}
    {:keep_state, %{data | compact_request: {:requested, summary}}, [{:reply, from, reply}]}
  end

  defp handle_common(_state, {:call, from}, {:dequeue, id}, data) do
    queue = :queue.delete_with(fn {queued_id, _} -> queued_id == id end, data.queue)

    if :queue.len(queue) < :queue.len(data.queue),
      do: broadcast(data, :prompt_dequeued, %{prompt_id: id, reason: :removed})

    {:keep_state, save_pending(%{data | queue: queue, gated: Map.delete(data.gated, id)}),
     [{:reply, from, :ok}]}
  end

  defp handle_common(_state, {:call, from}, :jobs, data),
    do: {:keep_state, data, [{:reply, from, Yach.Session.Jobs.list(data.session.id)}]}

  # The model learns of a user kill with its next turn, rather than being woken.
  defp handle_common(_state, {:call, from}, {:kill_job, id}, data) do
    with :ok <- Yach.Session.Jobs.kill(data.session.id, id),
         {:ok, job} <- Yach.Session.Jobs.output(data.session.id, id) do
      {data, actions} = hold_job_notice(data, job)
      {:keep_state, data, [{:reply, from, :ok} | actions]}
    else
      error -> {:keep_state, data, [{:reply, from, error}]}
    end
  end

  defp handle_common(_state, {:call, from}, :queue, data) do
    queue = for {id, text} <- :queue.to_list(data.queue), do: %{prompt_id: id, text: text}
    {:keep_state, data, [{:reply, from, queue}]}
  end

  defp handle_common(_state, {:call, from}, :info, data) do
    info =
      data.session
      |> Map.take([:id, :root_session_id, :team_id, :parent_session_id, :handle, :model, :cwd])
      |> Map.put(:permission_mode, mode(data.session))
      |> Map.put(:reasoning_effort, effort(data.session))

    {:keep_state, data, [{:reply, from, info}]}
  end

  defp handle_common(_state, {:call, from}, {:credential, name}, data) do
    Task.Supervisor.start_child(data.tasks, fn ->
      GenStateMachine.reply(from, credential(name))
    end)

    {:keep_state, data}
  end

  defp handle_common(_state, {:call, from}, {:set_model, model}, data) do
    case Store.update_session(data.session, %{model: model}) do
      {:ok, session} ->
        broadcast(data, :model_changed, %{model: model})
        fire(data, "PostModelSwitch", %{"model" => model, "previous_model" => data.session.model})
        data = %{data | session: session}
        notify(data, "model_changed", %{"model" => model})
        {:keep_state, data, [{:reply, from, :ok}]}

      {:error, _changeset} = error ->
        {:keep_state, data, [{:reply, from, error}]}
    end
  end

  defp handle_common(_state, {:call, from}, {:set_mode, mode}, data)
       when mode in [:ask, :auto, :yolo] do
    case Store.update_session(data.session, %{permission_mode: Atom.to_string(mode)}) do
      {:ok, session} ->
        broadcast(data, :mode_changed, %{mode: mode})
        {:keep_state, %{data | session: session}, [{:reply, from, :ok}]}

      {:error, _} = error ->
        {:keep_state, data, [{:reply, from, error}]}
    end
  end

  defp handle_common(_state, {:call, from}, {:set_effort, effort}, data) do
    case Store.update_session(data.session, %{reasoning_effort: effort && Atom.to_string(effort)}) do
      {:ok, session} ->
        broadcast(data, :effort_changed, %{effort: effort})
        {:keep_state, %{data | session: session}, [{:reply, from, :ok}]}

      {:error, _} = error ->
        {:keep_state, data, [{:reply, from, error}]}
    end
  end

  defp handle_common(_state, {:call, from}, {:use_skill, skill}, data) do
    skills = Enum.reject(data.skills, &(&1.name == skill.name)) ++ [skill]
    {:keep_state, %{data | skills: skills}, [{:reply, from, :ok}]}
  end

  defp handle_common(_state, {:call, from}, {:command, name, args}, data) do
    %{id: session_id, cwd: cwd, model: model} = data.session

    case Enum.find(Yach.Plugins.entries(cwd).commands, &(&1.name == name)) do
      %Yach.Command.Entry{} = entry ->
        context =
          Map.merge(agent_label(data.session), %{
            session_id: session_id,
            cwd: cwd,
            model: model,
            server: self(),
            ui_server: ui_server(data.session)
          })

        task =
          Task.Supervisor.async_nolink(data.tasks, fn -> run_command(entry, args, context) end)

        commands = Map.put(data.commands, task.ref, {name, task.pid})

        {:keep_state, %{data | commands: commands},
         [
           {:reply, from, :ok},
           {{:timeout, {:command, task.ref}}, data.command_timeout, :command_timeout}
         ]}

      nil ->
        {:keep_state, data,
         [{:reply, from, {:error, %Yach.Error.Command.UnknownCommand{name: name}}}]}
    end
  end

  defp handle_common(_state, :info, {ref, result}, %{commands: commands} = data)
       when is_map_key(commands, ref) do
    Process.demonitor(ref, [:flush])
    finish_command(data, ref, result)
  end

  defp handle_common(_state, :info, {:DOWN, ref, :process, _pid, reason}, %{commands: c} = data)
       when is_map_key(c, ref) do
    {name, _pid} = Map.fetch!(c, ref)
    finish_command(data, ref, {:error, %Yach.Error.Command.Crashed{name: name, reason: reason}})
  end

  defp handle_common(_state, {:timeout, {:command, ref}}, :command_timeout, data) do
    {name, pid} = Map.fetch!(data.commands, ref)
    Task.Supervisor.terminate_child(data.tasks, pid)
    Process.demonitor(ref, [:flush])
    timeout = %Yach.Error.Command.Timeout{name: name, timeout: data.command_timeout}
    finish_command(data, ref, {:error, timeout})
  end

  defp handle_common(_state, {:call, from}, {:ui, :notify, text}, data) do
    broadcast(data, :ui_notify, %{text: text})
    {:keep_state, data, [{:reply, from, :ok}]}
  end

  defp handle_common(_state, {:call, from}, {:ui, :open_url, url}, data) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and host not in [nil, ""] ->
        broadcast(data, :ui_open_url, %{url: url})
        {:keep_state, data, [{:reply, from, :ok}]}

      _other ->
        {:keep_state, data, [{:reply, from, {:error, :unsupported}}]}
    end
  end

  defp handle_common(_state, {:call, from}, {:ui, :segment, source, key, segment}, data)
       when is_binary(key) do
    case sanitize_segment(segment) do
      :invalid ->
        {:keep_state, data, [{:reply, from, {:error, :unsupported}}]}

      segment ->
        {:keep_state, put_segment(data, source, key, segment), [{:reply, from, :ok}]}
    end
  end

  defp handle_common(_state, {:call, from}, {:ui, :panel, source, name, values}, data)
       when is_binary(name) and (is_nil(values) or is_map(values)) do
    {data, reply, actions} = plugin_panel(data, "#{source}/#{name}", values, source)
    {:keep_state, data, [{:reply, from, reply} | actions]}
  end

  defp handle_common(_state, {:call, from}, {:ui, kind, source, prompt, timeout, extra}, data)
       when kind in [:confirm, :input] and is_binary(prompt) and is_integer(timeout) and
              timeout >= 0 and is_map(extra) do
    open_request(from, kind, source, prompt, timeout, extra, data)
  end

  defp handle_common(
         _state,
         {:call, from},
         {:ui, :select, source, prompt, timeout, %{options: options, multi: multi} = extra},
         data
       )
       when is_binary(prompt) and is_integer(timeout) and timeout >= 0 and is_list(options) and
              is_boolean(multi) do
    open_request(from, :select, source, prompt, timeout, extra, data)
  end

  defp handle_common(_state, {:call, from}, {:ui_reply, request_id, result}, data) do
    {caller, _tag} = from

    case data.requests do
      %{^request_id => %{client_pid: ^caller, kind: kind}} ->
        {:keep_state, close_request(data, request_id, normalize_reply(kind, result)),
         [{:reply, from, :ok}, {{:timeout, {:ui, request_id}}, :cancel}]}

      _ ->
        {:keep_state, data, [{:reply, from, {:error, :unknown_request}}]}
    end
  end

  defp handle_common(_state, {:timeout, {:ui, request_id}}, :ui_timeout, data) do
    {:keep_state, close_request(data, request_id, {:error, :timeout})}
  end

  defp handle_common(_state, {:call, from}, :attach_client, data) do
    {pid, _tag} = from
    client = %{pid: pid, ref: Process.monitor(pid), id: Ecto.UUID.generate()}

    {:keep_state, %{data | clients: data.clients ++ [client]},
     [{:reply, from, {:ok, client.id}}, {{:timeout, :vcs}, 0, :vcs_poll}]}
  end

  defp handle_common(_state, {:call, from}, :detach_client, data) do
    {pid, _tag} = from
    {:keep_state, drop_client(data, pid, {:error, :cancelled}), [{:reply, from, :ok}]}
  end

  defp handle_common(_state, :cast, {:prepared, call_id, name, arguments}, data) do
    if Enum.any?(data.pending, fn {_ref, {call, _pid}} -> call.id == call_id end) do
      broadcast(data, :tool_call_prepared, %{
        tool_call_id: call_id,
        name: name,
        arguments: arguments
      })

      {:keep_state, %{data | prepared: Map.put(data.prepared, call_id, {name, arguments})}}
    else
      {:keep_state, data}
    end
  end

  defp handle_common(_state, :cast, {:permission, call_id, decision}, data) do
    if Enum.any?(data.pending, fn {_ref, {call, _pid}} -> call.id == call_id end) do
      {:keep_state, %{data | permissions: Map.put(data.permissions, call_id, decision)}}
    else
      {:keep_state, data}
    end
  end

  defp handle_common(_state, :cast, {:hook_context, contexts}, data),
    do: {:keep_state, %{data | hook_context: data.hook_context ++ contexts}}

  defp handle_common(_state, :cast, {:hook_halt, reason}, %{turn_id: turn_id} = data)
       when turn_id != nil,
       do: {:keep_state, %{data | halt: reason}}

  defp handle_common(_state, :cast, {:hook_halt, _reason}, data), do: {:keep_state, data}

  defp handle_common(_state, :cast, {:clear_source, source}, data) do
    data =
      Enum.reduce(data.segments, data, fn
        {{^source, key}, _segment}, acc -> put_segment(acc, source, key, nil)
        _other, acc -> acc
      end)

    stale = for {id, %{source: ^source}} <- data.requests, do: id
    {:keep_state, Enum.reduce(stale, data, &close_request(&2, &1, {:error, :cancelled}))}
  end

  defp handle_common(_state, :info, {ref, {result, _audit}}, %{panel_runs: runs} = data)
       when is_map_key(runs, ref) do
    Process.demonitor(ref, [:flush])
    finish_panel_run(data, ref, result)
  end

  defp handle_common(
         _state,
         :info,
         {:DOWN, ref, :process, _pid, reason},
         %{panel_runs: runs} = data
       )
       when is_map_key(runs, ref),
       do: finish_panel_run(data, ref, {:error, "crashed: " <> Exception.format_exit(reason)})

  defp handle_common(_state, :info, {ref, {result, audit}}, %{pending: pending} = data)
       when is_map_key(pending, ref) do
    Process.demonitor(ref, [:flush])
    finish_tool(data, ref, result, audit)
  end

  defp handle_common(
         _state,
         :info,
         {:DOWN, ref, :process, _pid, reason},
         %{pending: pending} = data
       )
       when is_map_key(pending, ref) do
    {call, _} = Map.fetch!(pending, ref)
    crashed = %Yach.Error.Tool.Crashed{name: call.name, reason: reason}
    finish_tool(data, ref, {:error, crashed}, nil)
  end

  defp handle_common(_state, {:timeout, call_id}, {:tool_timeout, timeout}, data) do
    case Enum.find(data.pending, fn {_, {call, _}} -> call.id == call_id end) do
      {ref, {call, pid}} ->
        Task.Supervisor.terminate_child(data.tasks, pid)
        Process.demonitor(ref, [:flush])
        error = %Yach.Error.Tool.Timeout{name: call.name, timeout: timeout}
        finish_tool(data, ref, {:error, error}, nil)

      nil ->
        {:keep_state, data}
    end
  end

  # A codemode script, in the foreground or as a background job, asks for a
  # nested tool call. It runs like a direct call, under the id `parent/seq`,
  # and its result goes back to the script instead of the history.
  defp handle_common(_state, {:call, from}, {:nested_tool, parent_id, name, arguments}, data) do
    cond do
      name == "codemode" ->
        {:keep_state, data, [{:reply, from, {:error, "a script cannot run codemode"}}]}

      not is_map_key(data.jobs, parent_id) and
          not Enum.any?(data.pending, fn {_, {call, _}} -> call.id == parent_id end) ->
        {:keep_state, data, [{:reply, from, {:error, "no running job #{parent_id}"}}]}

      true ->
        seq = data.nested_seq + 1
        id = "#{parent_id}/#{seq}"
        call = %Sycophant.ToolCall{id: id, name: name, arguments: arguments}
        nested = Map.put(data.nested, id, %{from: from, parent: parent_id})
        data = %{data | nested_seq: seq, nested: nested}
        {data, actions} = start_tools(data, [call])
        {:keep_state, data, actions}
    end
  end

  defp handle_common(_state, :info, {:DOWN, ref, :process, pid, _reason}, data) do
    cond do
      Enum.any?(data.clients, &(&1.ref == ref)) ->
        {:keep_state, drop_client(data, pid, {:error, :client_lost})}

      request = Enum.find(data.requests, fn {_id, r} -> r.caller_ref == ref end) ->
        {id, _} = request
        {:keep_state, close_request(data, id, nil)}

      true ->
        {:keep_state, data}
    end
  end

  defp handle_common(state, :info, {:plugins, :node_down, plugin_id}, data),
    do: handle_common(state, :cast, {:clear_source, plugin_id}, sync_plugin_panels(data))

  defp handle_common(_state, :info, {:plugins, :restarted}, data) do
    cwd = data.session.cwd
    Task.Supervisor.start_child(data.tasks, fn -> reload_plugins(cwd) end)
    {:keep_state, data}
  end

  defp handle_common(_state, :info, {:plugins, :changed}, data) do
    broadcast(data, :plugins_changed, %{})
    {:keep_state, data |> sync_plugin_panels() |> refresh_listeners()}
  end

  # The stamp is kept apart from `jobs`, since a fast job can finish before
  # the result of the call that started it.
  defp handle_common(_state, :info, {:job, :started, id, call_id}, data) do
    data = %{
      data
      | jobs: Map.put(data.jobs, id, call_id),
        stamps: Map.put(data.stamps, call_id, {"job", id})
    }

    {:keep_state, apply_jobs_segment(data)}
  end

  defp handle_common(state, :info, {:job, :finished, job}, data) do
    {data, actions} = hold_job_notice(data, job)

    # A message instead of a next_event, so finishes already in the mailbox
    # join the same turn.
    if state == :idle, do: send(self(), :drain_notices)
    {:keep_state, data, actions}
  end

  defp handle_common(state, :info, {:agent, :result, result}, data) do
    data = save_pending(%{data | notices: [agent_notice(result) | data.notices]})
    if state == :idle, do: send(self(), :drain_notices)
    {:keep_state, data}
  end

  defp handle_common(
         state,
         :info,
         {:agent, :message, %{from: _, text: _, hop: _, wake: wake} = message},
         data
       ) do
    data = save_pending(%{data | notices: [message_notice(message) | data.notices]})

    # Drained at once, so a team checking idle expiry next sees the turn.
    if wake and state == :idle,
      do: {:keep_state, data, [{:next_event, :internal, :drain_queue}]},
      else: {:keep_state, data}
  end

  defp handle_common(_state, :info, {:team, :widget, lines}, data),
    do: {:keep_state, put_widget(data, "core", "agents", lines)}

  defp handle_common(_state, :info, {:agent, :spawned, handle, call_id}, data),
    do: {:keep_state, %{data | stamps: Map.put(data.stamps, call_id, {"agent", handle})}}

  defp handle_common(_state, :info, {:agent, :closed, handle, call_id}, data) do
    stamps =
      Map.update(data.stamps, call_id, {"agent_closed", [handle]}, fn {"agent_closed", handles} ->
        {"agent_closed", handles ++ [handle]}
      end)

    {:keep_state, %{data | stamps: stamps}}
  end

  defp handle_common(_state, :info, {:job, :closed, id, call_id}, data) do
    {data, actions} = interrupt_children(data, id, [])

    data = %{
      data
      | jobs: Map.delete(data.jobs, id),
        nested_audit: Map.delete(data.nested_audit, id),
        stamps: Map.put(data.stamps, call_id, {"job_closed", id})
    }

    {:keep_state, apply_jobs_segment(data), actions}
  end

  defp handle_common(_state, :info, _message, data), do: {:keep_state, data}

  defp handle_common(_state, {:call, from}, _request, data) do
    {:keep_state, data, [{:reply, from, {:error, :unsupported}}]}
  end

  defp handle_common(_state, {:timeout, :cache_cold}, :cold, data),
    do: {:keep_state, apply_cache_segment(data, :cold)}

  defp handle_common(_state, _event, _content, data), do: {:keep_state, data}

  defp request_model(data) do
    data = %{data | steps: data.steps + 1}
    {line, tool_choice} = budget_decoration(data)
    data = persist_budget_line(data, line, meter_line(data))
    server = self()
    stream_ref = make_ref()
    stream = &send(server, {:chunk, stream_ref, &1})
    rows = Compaction.model_view(data.history)
    %{id: session_id, model: model} = session = data.session
    metadata = %{session_id: session_id, model: model}
    context = request_context(session, server)
    opts = [effort: effort(data.session), kind: :turn, tool_choice: tool_choice]

    task =
      Task.Supervisor.async_nolink(data.tasks, fn ->
        :ok = acquire_slot(session)

        :telemetry.span([:yach, :model_request], metadata, fn ->
          {prepare_request(session, rows, model, stream, context, opts), metadata}
        end)
      end)

    %{data | request_ref: task.ref, request_pid: task.pid, stream_ref: stream_ref}
  end

  defp request_context(session, server) do
    %{
      session_id: session.id,
      cwd: session.cwd,
      model: session.model,
      server: server,
      ui_server: ui_server(session),
      source: "core"
    }
  end

  # Runs in the request task, which holds the slot until it exits. A call cut
  # short by a team restart is retried once against the new team.
  defp acquire_slot(%{parent_session_id: nil}), do: :ok

  defp acquire_slot(session) do
    Yach.Team.acquire_slot(session.id)
  catch
    :exit, _team_restarted -> Yach.Team.acquire_slot(session.id)
  end

  # Cast straight to a running team: `Yach.Team` could start one, whose init
  # calls back into this server.
  defp cancel_descendants(%{session: %{id: id, team_id: team_id}}) do
    case Registry.whereis({:team, team_id}) do
      nil -> :ok
      team -> GenServer.cast(team, {:cancel_descendants, id})
    end
  end

  # `opts` holds `:kind`, `:effort`, `:extra` (messages appended to the
  # outgoing history only, never persisted) and `:tool_choice`.
  defp prepare_request(session, rows, model, stream, context, opts) do
    with :ok <- Yach.Plugins.await_installs(context.cwd),
         {:ok, snapshot} <- Yach.Plugins.snapshot(context.cwd),
         specs =
           snapshot.tools |> Enum.map(& &1.spec) |> Enum.filter(&allowed_tool?(session, &1.name)),
         names = Enum.map(specs, & &1.name),
         system_prompt =
           Yach.Prompt.system(
             session.system_prompt,
             context.cwd,
             # `enabled/2` drops blacklisted skills, so the listing never offers one.
             Yach.Skills.enabled(context.cwd),
             Yach.Instructions.list(context.cwd),
             names,
             [
               {:panels, panels_prompt(session)},
               {:memories, if("memory" in names, do: session.memory_prompt, else: "")}
               | agents_prompt(session)
             ]
           ),
         payload = Payload.model_payload(system_prompt, rows, model, specs),
         {:ok, %{system_prompt: prompt, context: blocks}} <-
           Yach.Hooks.before_model(snapshot, payload, context) do
      history = Enum.map(rows, & &1.message) ++ Keyword.get(opts, :extra, [])
      prompt = join_prompt([prompt | blocks])
      safe_request(model, prompt, history, stream, specs, context, opts)
    end
  end

  # Read from the store so root and teammates see the same boards; values are
  # left out so the prompt stays cacheable across `set` calls.
  defp panels_prompt(%{team_id: team_id}),
    do: team_id |> Store.list_session_panels() |> Enum.map(&Panel.from_row/1) |> Panel.prompt()

  defp snapshot_memory(%{memory_prompt: nil} = session) do
    if allowed_tool?(session, "memory") do
      prompt = session.cwd |> Yach.Memory.list() |> Yach.Memory.prompt()
      Store.put_memory_prompt(session, prompt)
    else
      session
    end
  end

  defp snapshot_memory(session), do: session

  defp agents_prompt(%{parent_session_id: nil, cwd: cwd}), do: [catalog: Yach.Agents.list(cwd)]

  defp agents_prompt(session) do
    {:ok, parent} = Store.fetch_session(session.parent_session_id)

    catalog =
      case Map.fetch!(session.agent_config, "allowed_subagents") do
        [] -> []
        allowed -> Enum.filter(Yach.Agents.list(session.cwd), &(&1.name in allowed))
      end

    [
      catalog: catalog,
      identity: %{handle: session.handle, parent: parent.handle || "root"},
      agent_tools: Map.fetch!(session.agent_config, "tools")
    ]
  end

  defp join_prompt(parts) do
    case Enum.reject(parts, &is_nil/1) do
      [] -> nil
      parts -> Enum.join(parts, "\n\n")
    end
  end

  # Re-raises any provider crash as a generic error so the original reason,
  # which may carry request contents, never reaches the crash log. Only the
  # crash's type and its stack, with arguments reduced to arities, are logged.
  defp safe_request(model, system_prompt, history, stream, specs, context, opts) do
    Yach.Provider.request(model, system_prompt, history, stream,
      tools: specs,
      session: context.session_id,
      reasoning_effort: opts[:effort],
      tool_choice: opts[:tool_choice],
      usage: usage_attribution(Keyword.fetch!(opts, :kind), context)
    )
  catch
    kind, reason ->
      stack = Enum.map(__STACKTRACE__, &drop_args/1)

      Logger.error(
        "model request crashed: #{crash_type(kind, reason, __STACKTRACE__)}\n" <>
          Exception.format_stacktrace(stack)
      )

      raise request_failed()
  end

  defp crash_type(:error, reason, stack),
    do: inspect(Exception.normalize(:error, reason, stack).__struct__)

  defp crash_type(kind, _reason, _stack), do: Atom.to_string(kind)

  defp drop_args({module, fun, args, location}) when is_list(args),
    do: {module, fun, length(args), location}

  defp drop_args(frame), do: frame

  # Agents with `max_turns` see where they stand on every request: a plain
  # step line, a wrap-up instruction from the warning threshold, and on the
  # final step an order to report with tools disabled. A retry past the final
  # step (an overflow compaction) still reads as the final step.
  defp budget_decoration(data) do
    case max_turns(data.session) do
      nil ->
        {nil, nil}

      m ->
        n = data.steps
        wrap_up = "nearly out: finish, or report done / remaining / needs"

        cond do
          n >= m ->
            {"final step #{m} of #{m}, tools disabled: report now", :none}

          n >= trunc(m * budget_warning(data.session)) ->
            {"step #{n} of #{m}, #{wrap_up}", nil}

          true ->
            {"step #{n} of #{m}", nil}
        end
    end
  end

  # The step line is persisted so every request extends the previous one's
  # prefix: a trailing unpersisted line would end each Anthropic cache entry
  # on text the next request never repeats. A retry that already ends on the
  # same line does not add it again. The meter rides on the same row, or on a
  # "meter" row of its own, which clients hide.
  defp persist_budget_line(data, nil, nil), do: data

  defp persist_budget_line(data, step, meter) do
    {text, key} =
      case {step, meter} do
        {nil, meter} -> {meter, "meter"}
        {step, nil} -> {step, "budget"}
        {step, meter} -> {step <> "; " <> meter, "budget"}
      end

    case List.last(Compaction.model_view(data.history)) do
      %{message: %{metadata: %{^key => true}, content: ^text}} -> data
      _ -> persist(data, %{Sycophant.Message.user(text) | metadata: %{key => true}})
    end
  end

  # What the model knows of its own context, so it can decide when to trim or
  # delegate. It follows tool results only, so a typed prompt stays the last
  # message, and starts at half the compaction threshold, when it matters.
  # Status rows are left out of the size so a retry computes the same line,
  # and nothing in it changes with time.
  defp meter_line(%{history: history, session: %{model: model}}) do
    rows = Enum.reject(history, &(&1.message.metadata["meter"] || &1.message.metadata["budget"]))
    threshold = Yach.Settings.get("compaction.threshold")

    with %{message: %{role: :tool_result}} <- List.last(rows),
         size when is_integer(size) <- Compaction.context_size(rows, model),
         window when is_integer(window) <- Yach.Models.context_window(model),
         true <- size >= threshold / 2 * window do
      "context: #{kilo(size)} of #{kilo(window)} tokens (#{round(size * 100 / window)}%), " <>
        "compaction at #{round(threshold * 100)}%"
    else
      _ -> nil
    end
  end

  defp kilo(tokens), do: "#{div(tokens + 500, 1_000)}k"

  defp max_turns(%{agent_config: %{"max_turns" => max_turns}}), do: max_turns
  defp max_turns(_session), do: nil

  defp budget_warning(%{agent_config: config}) do
    config["budget_warning"] || Yach.Team.limits().budget_warning
  end

  defp exhausted?(data) do
    max_turns = max_turns(data.session)
    max_turns != nil and data.steps >= max_turns
  end

  defp request_failed do
    %Yach.Error.Provider.RequestFailed{cause: %RuntimeError{message: "model request crashed"}}
  end

  defp mode(session) do
    case Mode.parse(session.permission_mode) do
      {:ok, mode} -> mode
      :error -> :ask
    end
  end

  @mode_order %{ask: 0, auto: 1, yolo: 2}

  # The strictest mode up the parent chain; an agent without its own mode
  # inherits. A missing parent row is a bug, so the match crashes.
  defp effective_mode(%{parent_session_id: nil} = session), do: mode(session)

  defp effective_mode(session) do
    {:ok, parent} = Store.fetch_session(session.parent_session_id)
    own = if session.permission_mode, do: mode(session), else: :yolo
    Enum.min_by([own, effective_mode(parent)], &@mode_order[&1])
  end

  defp agent_label(%{parent_session_id: nil}), do: %{}
  defp agent_label(session), do: %{handle: session.handle, agent: session.agent}

  defp agent_context(%{parent_session_id: nil}), do: %{}

  defp agent_context(session) do
    {:ok, parent} = Store.fetch_session(session.parent_session_id)

    %{
      handle: session.handle,
      agent: session.agent,
      parent_agent: parent.agent || "root",
      isolated: false
    }
  end

  defp allowed_tool?(_session, "agents"), do: true
  defp allowed_tool?(%{agent_config: nil}, _name), do: true

  defp allowed_tool?(%{agent_config: %{"tools" => patterns}}, name) do
    Enum.any?(patterns, &(&1 == "*" or &1 == name or glob_match?(&1, name))) or
      (name == "mcp" and
         Enum.any?(
           patterns,
           &(String.contains?(&1, "__") and not String.starts_with?(&1, "a2a__"))
         )) or
      (name == "a2a" and Enum.any?(patterns, &String.starts_with?(&1, "a2a__")))
  end

  defp glob_match?(pattern, name) do
    String.contains?(pattern, "*") and
      pattern
      |> String.split("*")
      |> Enum.map_join(".*", &Regex.escape/1)
      |> then(&Regex.match?(~r/\A#{&1}\z/, name))
  end

  defp effort(session), do: Yach.Session.parse_effort(session.reasoning_effort)

  defp credential(:chatgpt), do: ChatGPT.access_token()
  defp credential(:claude), do: Claude.access_token()
  defp credential(provider), do: ApiKey.fetch(provider)

  defp empty_summary do
    %Yach.Error.Provider.RequestFailed{cause: %RuntimeError{message: "empty summary"}}
  end

  defp start_tools(data, calls) do
    case Yach.Plugins.snapshot(data.session.cwd) do
      {:ok, snapshot} -> start_tool_tasks(data, calls, snapshot)
      {:error, error} -> fail_tools(data, calls, error)
    end
  end

  defp start_tool_tasks(data, calls, snapshot) do
    session = data.session

    base = Yach.Hooks.budget(snapshot, "before_tool_call") + tool_hook_budget(data)

    started =
      Enum.map(calls, fn call ->
        timeout = base + call_timeout(call, data.tool_timeout)
        context = tool_context(data, timeout)

        task =
          Task.Supervisor.async_nolink(data.tasks, fn ->
            run_tool(call, context, snapshot, session)
          end)

        broadcast(data, :tool_call_started, %{tool_call: call})
        {task, call, timeout}
      end)

    pending = Map.new(started, fn {task, call, _} -> {task.ref, {call, task.pid}} end)

    actions =
      for {_task, call, timeout} <- started,
          do: {{:timeout, call.id}, timeout, {:tool_timeout, timeout}}

    {%{data | pending: Map.merge(data.pending, pending)}, actions}
  end

  # A bash call's own `timeout_s` runs on top of the session deadline, which
  # still covers the permission check before the command starts.
  defp call_timeout(%{name: "bash", arguments: %{"timeout_s" => seconds}}, timeout)
       when is_integer(seconds) and seconds > 0,
       do: timeout + seconds * 1_000

  defp call_timeout(_call, timeout), do: timeout

  defp tool_context(%{session: session} = data, timeout) do
    data
    |> hook_context()
    |> Map.merge(agent_context(session))
    |> Map.merge(%{
      session_id: session.id,
      cwd: session.cwd,
      server: self(),
      ui_server: ui_server(session),
      source: "core",
      deadline_ms: System.monotonic_time(:millisecond) + timeout,
      mode: effective_mode(session),
      model: session.model,
      turn_id: data.turn_id
    })
  end

  defp fail_tools(data, calls, error) do
    audit = %{policy: "unavailable", hook_id: nil}
    for call <- calls, do: broadcast(data, :tool_call_started, %{tool_call: call})
    refs = Enum.map(calls, &{make_ref(), &1})
    pending = Map.new(refs, fn {ref, call} -> {ref, {call, nil}} end)
    actions = for {ref, _call} <- refs, do: {:next_event, :info, {ref, {{:error, error}, audit}}}
    {%{data | pending: Map.merge(data.pending, pending)}, actions}
  end

  defp run_tool(call, context, snapshot, session) do
    context = Map.put(context, :tool_call_id, call.id)
    metadata = %{session_id: context.session_id, tool_call_id: call.id, tool_name: call.name}

    :telemetry.span([:yach, :tool_call], metadata, fn ->
      {result, audit} = execute_tool(call, context, snapshot, session)
      stop = Map.merge(metadata, %{policy: audit.policy, hook_id: audit.hook_id})
      {{result, audit}, stop}
    end)
  end

  defp execute_tool(call, context, snapshot, session) do
    with {:ok, call, entry} <- Proxy.resolve(call, snapshot),
         :ok <- check_allowed(session, call.name),
         {:ok, call, context} <- pre_tool(call, entry, snapshot, context),
         {:ok, arguments, hook_id} <- Yach.Hooks.before_tool(snapshot, entry, call, context),
         :ok <- check_panel_background(context, arguments),
         :ok <- check_a2a_target(call.name, arguments) do
      GenServer.cast(context.server, {:prepared, call.id, call.name, arguments})
      result = Yach.Tool.Entry.call(entry, arguments, context)

      {post_tool(%{call | arguments: arguments}, result, context),
       %{policy: "allowed", hook_id: hook_id}}
    else
      {:error, reason} when is_binary(reason) ->
        {{:error, reason}, %{policy: "denied", hook_id: nil}}

      {:error, %Yach.Error.Hook.Denied{} = error} ->
        {{:error, error}, %{policy: "denied", hook_id: error.hook_id}}

      {:error, error} ->
        {{:error, error}, %{policy: "failed", hook_id: Map.get(error, :hook_id)}}
    end
  end

  defp check_allowed(session, name) do
    if allowed_tool?(session, name),
      do: :ok,
      else: {:error, "tool #{name} is not available to agent #{session.handle}"}
  end

  # Hooks may rewrite the arguments, so the effective ones are checked again:
  # a background job would outlive the panel and report to the model.
  defp check_panel_background(%{panel_run: run}, %{"background" => bg})
       when run != nil and bg not in [nil, false],
       do: {:error, "panel runs cannot run in the background"}

  defp check_panel_background(_context, _arguments), do: :ok

  # Permissions and allowlists checked `a2a__<agent>`; a hook may rewrite the
  # arguments but not the agent or action the call reaches, nor turn a read
  # into a send.
  defp check_a2a_target("a2a__" <> id, %{"action" => action, "agent" => id})
       when action in ["send", "cancel"],
       do: :ok

  defp check_a2a_target("a2a__" <> _id, _arguments),
    do: {:error, "a hook may not change the A2A agent or action of a call"}

  defp check_a2a_target("a2a", %{"action" => action}) when action in ["send", "cancel"],
    do: {:error, "a hook may not change the A2A agent or action of a call"}

  defp check_a2a_target(_name, _arguments), do: :ok

  defp run_command(entry, args, context) do
    metadata = %{session_id: context.session_id, command_name: entry.name}

    :telemetry.span([:yach, :command], metadata, fn ->
      {normalize_command(entry.name, Yach.Command.Entry.call(entry, args, context)), metadata}
    end)
  end

  defp finish_command(data, ref, result) do
    {{name, _pid}, commands} = Map.pop(data.commands, ref)
    broadcast(data, :command_finished, %{name: name, result: result})
    {:keep_state, %{data | commands: commands}, [{{:timeout, {:command, ref}}, :cancel}]}
  end

  defp normalize_command(_name, :ok), do: :ok
  defp normalize_command(_name, {:error, error} = result) when is_exception(error), do: result

  defp normalize_command(name, {:error, reason}),
    do: {:error, %Yach.Error.Command.Failed{name: name, reason: reason}}

  defp normalize_command(name, other),
    do: {:error, %Yach.Error.Command.Failed{name: name, reason: {:bad_return, other}}}

  defp finish_tool(data, ref, result, audit) do
    {{call, _pid}, pending} = Map.pop(data.pending, ref)
    {prepared, prepared_rest} = Map.pop(data.prepared, call.id)
    {name, arguments} = prepared || {call.name, nil}
    {permission, permissions} = Map.pop(data.permissions, call.id)
    audit = audit || %{policy: if(prepared, do: "allowed", else: "unavailable"), hook_id: nil}

    {stamp, stamps} = Map.pop(data.stamps, call.id)
    audit_metadata = tool_audit_metadata(audit, arguments, permission, stamp)
    {result, images} = normalize(call, result)

    data = %{
      data
      | prepared: prepared_rest,
        permissions: permissions,
        pending: pending,
        stamps: stamps
    }

    actions = [{{:timeout, call.id}, :cancel}]
    # The call that ran: the inner tool of an `mcp` proxy call, with the
    # arguments the hooks approved.
    effective = %{call | name: name, arguments: arguments || call.arguments}

    if Map.has_key?(data.nested, call.id) do
      data = reply_nested(data, call, result, audit.policy)
      tool_finished(data, call, result)
      maybe_skill_loaded(data, effective, result)
      {:keep_state, hold_images(data, effective, images), actions}
    else
      {data, actions} = interrupt_children(data, call.id, actions)
      {nested_calls, nested_audit} = Map.pop(data.nested_audit, call.id, {[], 0})
      message = tool_result_message(call, result, audit_metadata)

      message =
        if name == "codemode" and effective.arguments["background"] != true,
          do: put_codemode_audit(message, nested_calls, message.content),
          else: message

      data =
        persist(
          %{
            data
            | nested_audit: nested_audit,
              batch: data.batch ++ [batch_entry(effective, result)]
          },
          message,
          false
        )

      tool_finished(data, call, result)
      broadcast(data, :message, %{message: List.last(data.history)})
      maybe_skill_loaded(data, effective, result)

      data |> hold_images(effective, images) |> continue_turn(actions)
    end
  end

  defp tool_audit_metadata(audit, arguments, permission, stamp) do
    metadata = %{
      "effective_arguments" => arguments,
      "policy" => audit.policy,
      "hook_id" => audit.hook_id
    }

    metadata = if permission, do: Map.put(metadata, "permission", permission), else: metadata

    case stamp do
      {key, id} -> Map.put(metadata, key, id)
      nil -> metadata
    end
  end

  defp continue_turn(data, actions) do
    if turn_pending?(data) do
      {:keep_state, data, actions}
    else
      finish_batch(observe_progress(data), actions)
    end
  end

  defp observe_progress(%{images: [_ | _]} = data), do: %{data | progress: []}

  defp observe_progress(data) do
    {history, period} = Progress.observe(data.progress, data.batch, data.session.cwd)

    if period do
      errors = Enum.count(data.batch, &Map.has_key?(&1, "error"))

      :telemetry.execute(
        [:yach, :turn, :repeated_tools],
        %{period: period, calls: length(data.batch), errors: errors},
        %{session_id: data.session.id, turn_id: data.turn_id}
      )
    end

    %{data | progress: history}
  end

  defp finish_batch(data, actions) do
    cond do
      exhausted?(data) ->
        {:next_state, :idle, data,
         actions ++ [{:next_event, :internal, {:turn_finished, :budget_exhausted}}]}

      data.halt ->
        halt_turn(data, actions)

      data.batch != [] and PortableHooks.active?(data.portable, "PostToolBatch") ->
        fields = %{"tool_calls" => data.batch}
        data = gate(%{data | batch: []}, :batch, "PostToolBatch", fields, nil)
        {:next_state, :generating, data, actions}

      true ->
        next_request(%{data | batch: []}, actions)
    end
  end

  defp turn_pending?(data),
    do: Enum.any?(data.pending, fn {_, {call, _}} -> not job_nested?(data, call.id) end)

  defp job_nested?(data, id) do
    case data.nested do
      %{^id => %{parent: parent}} -> is_map_key(data.jobs, parent)
      _ -> false
    end
  end

  # Answers the script waiting on a nested call and records the call for the
  # parent's audit metadata, since no message of its own is persisted.
  defp reply_nested(data, call, result, policy) do
    {%{from: from, parent: parent}, nested} = Map.pop(data.nested, call.id)

    {reply, status} =
      case result do
        {:ok, text} ->
          {{:ok, text}, "ok"}

        {:error, %Yach.Error.Tool.Interrupted{} = e} ->
          {{:error, Exception.message(e)}, "interrupted"}

        {:error, e} ->
          {{:error, Exception.message(e)}, "error"}
      end

    GenServer.reply(from, reply)
    entry = %{"id" => call.id, "tool" => call.name, "status" => status, "policy" => policy}
    {calls, bytes} = Map.get(data.nested_audit, parent, {[], 0})

    audit =
      Map.put(data.nested_audit, parent, {[entry | calls], bytes + byte_size(elem(reply, 1))})

    %{data | nested: nested, nested_audit: audit}
  end

  # A script that ended (timed out, crashed, was denied) cannot receive the
  # results of nested calls still running, so they are interrupted.
  defp interrupt_children(data, parent_id, actions) do
    prefix = parent_id <> "/"

    data.pending
    |> Enum.filter(fn {_, {call, _}} -> String.starts_with?(call.id, prefix) end)
    |> Enum.reduce({data, actions}, fn {ref, {call, pid}}, {acc, actions} ->
      Task.Supervisor.terminate_child(acc.tasks, pid)
      Process.demonitor(ref, [:flush])
      error = %Yach.Error.Tool.Interrupted{name: call.name}

      acc =
        reply_nested(%{acc | pending: Map.delete(acc.pending, ref)}, call, {:error, error}, nil)

      tool_finished(acc, call, {:error, error})
      {acc, [{{:timeout, call.id}, :cancel} | actions]}
    end)
  end

  defp maybe_skill_loaded(data, %{name: "read", arguments: %{"path" => path}}, {:ok, _})
       when is_binary(path) do
    cwd = data.session.cwd
    path = Path.expand(path, cwd)

    with "SKILL.md" <- Path.basename(path),
         %Yach.Skill{} = skill <- Enum.find(Yach.Skills.enabled(cwd), &(&1.path == path)) do
      skill_loaded(data, skill.name, path, :model)
    else
      _ -> :ok
    end
  end

  defp maybe_skill_loaded(data, %{name: "skill", arguments: %{"name" => name}}, {:ok, _})
       when is_binary(name) do
    case Yach.Tools.Skill.find(data.session.cwd, name) do
      {:ok, skill} ->
        skill_loaded(data, skill.name, skill.path, :model)

      {:error, _} ->
        :ok
    end
  end

  defp maybe_skill_loaded(_data, _call, _result), do: :ok

  defp skill_loaded(data, name, path, source) do
    Yach.Skills.record_load(name, source, %{session_id: data.session.id, cwd: data.session.cwd})
    broadcast(data, :skill_loaded, %{name: name, path: path, source: source})
  end

  # A tool result is text only, so the pictures a tool returned are held as a
  # user message and sent once every result of the turn is in. A turn that
  # ends first (cancelled, out of budget) drops them.
  defp hold_images(data, call, images) do
    parts =
      for %{media_type: type, data: base64} when is_binary(type) and is_binary(base64) <- images,
          {:ok, image} <- [Images.part(type, base64)],
          do: image

    if parts == [] do
      data
    else
      text = %Sycophant.Message.Content.Text{text: image_caption(call, length(parts))}
      meta = %{"tool_images" => %{"tool_call_id" => call.id}}
      message = %{Sycophant.Message.user([text | parts]) | metadata: meta}
      %{data | images: [message | data.images]}
    end
  end

  defp image_caption(call, count) do
    noun = if count == 1, do: "image", else: "#{count} images"

    case call.arguments do
      %{"path" => path} when is_binary(path) -> "[#{noun} from #{call.name}: #{path}]"
      _arguments -> "[#{noun} from #{call.name}]"
    end
  end

  # A tool's return as its `{:ok, text} | {:error, exception}` result and the
  # pictures it carried.
  defp normalize(_call, {:ok, text, images}) when is_list(images), do: {{:ok, text}, images}
  defp normalize(_call, {:ok, _} = result), do: {result, []}
  defp normalize(_call, {:error, error}) when is_exception(error), do: {{:error, error}, []}

  defp normalize(call, {:error, reason}),
    do: {{:error, %Yach.Error.Tool.Failed{name: call.name, reason: reason}}, []}

  defp tool_result_message(call, result, audit_metadata) do
    {content, status} =
      case result do
        {:ok, text} -> {text, "ok"}
        {:error, error} -> {Exception.message(error), "error"}
      end

    message = Sycophant.Message.tool_result(call, content)

    %{
      message
      | metadata: message.metadata |> Map.merge(audit_metadata) |> Map.put("status", status)
    }
  end

  defp open_request(from, kind, source, prompt, timeout, extra, data) do
    case data.clients do
      [] ->
        ui_telemetry(data, :stop, kind, source, :no_client)
        {:keep_state, data, [{:reply, from, {:error, :no_client}}]}

      [client | _] ->
        {caller, _tag} = from
        request_id = make_ref()

        request = %{
          from: from,
          client_pid: client.pid,
          caller_ref: Process.monitor(caller),
          source: source,
          kind: kind
        }

        ui_telemetry(data, :start, kind, source, nil)

        event =
          Map.merge(extra, %{
            request_id: request_id,
            client_id: client.id,
            kind: kind,
            prompt: prompt,
            source: source
          })

        broadcast(data, :ui_request, event)

        {:keep_state, %{data | requests: Map.put(data.requests, request_id, request)},
         [{{:timeout, {:ui, request_id}}, timeout, :ui_timeout}]}
    end
  end

  defp close_request(data, request_id, reply) do
    case Map.pop(data.requests, request_id) do
      {nil, _} ->
        data

      {request, requests} ->
        Process.demonitor(request.caller_ref, [:flush])
        if reply, do: GenStateMachine.reply(request.from, reply)
        ui_telemetry(data, :stop, request.kind, request.source, outcome(reply))
        broadcast(data, :ui_request_closed, %{request_id: request_id})
        %{data | requests: requests}
    end
  end

  defp drop_client(data, pid, reply) do
    {gone, clients} = Enum.split_with(data.clients, &(&1.pid == pid))
    for client <- gone, do: Process.demonitor(client.ref, [:flush])
    stale = for {id, %{client_pid: ^pid}} <- data.requests, do: id
    Enum.reduce(stale, %{data | clients: clients}, &close_request(&2, &1, reply))
  end

  defp normalize_reply(:confirm, {:ok, approved}) when is_boolean(approved), do: {:ok, approved}
  defp normalize_reply(:input, {:ok, text}) when is_binary(text), do: {:ok, text}

  defp normalize_reply(:select, {:ok, labels} = reply) when is_list(labels) do
    if Enum.all?(labels, &is_binary/1), do: reply, else: {:error, :cancelled}
  end

  defp normalize_reply(_kind, _other), do: {:error, :cancelled}

  defp outcome({:ok, true}), do: :ok
  defp outcome({:ok, text}) when is_binary(text), do: :ok
  defp outcome({:ok, labels}) when is_list(labels), do: :ok
  defp outcome({:ok, false}), do: :declined
  defp outcome({:error, reason}), do: reason
  defp outcome(nil), do: :caller_gone

  defp ui_telemetry(data, phase, kind, source, outcome) do
    :telemetry.execute(
      [:yach, :ui, :request, phase],
      %{system_time: System.system_time()},
      %{session_id: data.session.id, kind: kind, source: source, outcome: outcome}
    )
  end

  defp persist(data, message, publish? \\ true) do
    {message, data} =
      if data.todo == data.todo_saved,
        do: {message, data},
        else:
          {%{message | metadata: Map.put(message.metadata || %{}, "todo", data.todo)},
           %{data | todo_saved: data.todo}}

    {:ok, row} =
      Store.insert_message(
        %{
          session_id: data.session.id,
          parent_id: List.last(data.history) && List.last(data.history).id,
          message: message
        },
        pending: pending(data)
      )

    if publish?, do: broadcast(data, :message, %{message: row})
    %{data | history: data.history ++ [row]}
  end

  defp status(data, status), do: tap(data, &broadcast(&1, :status_changed, %{status: status}))

  defp put_widget(data, source, key, lines) do
    widgets =
      if lines,
        do: Map.put(data.widgets, {source, key}, lines),
        else: Map.delete(data.widgets, {source, key})

    broadcast(data, :ui_widget, %{source: source, key: key, lines: lines})
    %{data | widgets: widgets}
  end

  defp todo_widget(widgets, todo) do
    case Todo.widget_lines(todo) do
      nil -> Map.delete(widgets, {"core", "todo"})
      lines -> Map.put(widgets, {"core", "todo"}, lines)
    end
  end

  # Panels belong to the root session, which teammates reach as their
  # `ui_server`; a teammate's own server only sees them when the root is down.
  # Declared plugins that are not built yet are built in the background.
  defp reload_plugins(cwd) do
    Yach.Plugins.reload(cwd)
    Yach.Plugins.install_missing(cwd)
  end

  defp panel_action(%{session: %{parent_session_id: parent}} = data, _args, _by)
       when not is_nil(parent),
       do: {data, {:error, "panels unavailable: root session not running"}, []}

  defp panel_action(data, %{"action" => "define"} = args, _by) do
    scope = if args["scope"] == "global", do: :global, else: :project

    with {:ok, structure} <- Panel.structure(args),
         :ok <- Yach.Panels.define(data.session.cwd, scope, structure) do
      note =
        if find_panel(data, structure["name"]) == :error,
          do: "",
          else: "; active panels keep their current shape until re-activated"

      {data, {:ok, "defined #{structure["name"]} (#{scope})#{note}"}, []}
    else
      error -> {data, error, []}
    end
  end

  # Activating an active panel changes nothing, except that a source that is
  # not approved asks again.
  defp panel_action(data, %{"action" => "activate", "name" => name}, _by) do
    with :error <- find_panel(data, name),
         {:ok, structure} <- Yach.Panels.fetch(data.session.cwd, name) do
      data |> put_panel(Panel.activate(structure)) |> activate_source(name)
    else
      {:ok, %{"source_status" => "not approved"}} -> activate_source(data, name)
      {:ok, panel} -> {data, {:ok, Panel.describe(panel)}, []}
      :error -> {data, {:error, ~s(no structure "#{name}"; define it or check /panels)}, []}
    end
  end

  defp panel_action(data, %{"action" => "deactivate", "name" => name}, _by) do
    case find_panel(data, name) do
      {:ok, panel} ->
        stop_dialogs(data, panel, ["approval_pid", "action_pid"])
        Store.delete_session_panel(data.session.id, name)
        {data, cancels} = stop_panel_runs(data, name)
        data = put_widget(data, "core", "panel:" <> name, nil)
        panels = Enum.reject(data.panels, &(&1["name"] == name))
        # Renumber so a later activation never ties with a stored position.
        for {panel, position} <- Enum.with_index(panels, 1),
            do: persist_panel(data.session.id, panel, position)

        {%{data | panels: panels}, {:ok, "deactivated #{name}"},
         [{{:timeout, {:panel, name}}, :cancel} | cancels]}

      :error ->
        {data, {:error, ~s(panel "#{name}" is not active)}, []}
    end
  end

  defp panel_action(data, %{"action" => "set", "name" => name} = args, by),
    do: set_panel(data, name, args["values"] || %{}, by, "model")

  defp panel_action(data, %{"action" => "list"}, _by) do
    active =
      case data.panels do
        [] -> "no active panels"
        panels -> Enum.map_join(panels, "\n", &Panel.describe/1)
      end

    available =
      case Yach.Panels.list(data.session.cwd) do
        [] -> "none"
        entries -> Enum.map_join(entries, ", ", &"#{&1.structure["name"]} (#{&1.scope})")
      end

    {data, {:ok, active <> "\navailable: " <> available}, []}
  end

  defp panel_action(data, %{"action" => action}, _by)
       when action in ["activate", "deactivate", "set"],
       do: {data, {:error, "missing name"}, []}

  defp panel_action(data, _args, _by), do: {data, {:error, "unknown action"}, []}

  # A plugin reaches only its own `<source>/<name>` panels. An empty map only
  # activates, so a plugin can show a panel only the model writes; removing a
  # panel that is not active is not an error, like clearing a segment.
  defp plugin_panel(data, name, nil, _source) do
    case find_panel(data, name) do
      {:ok, _panel} -> panel_action(data, %{"action" => "deactivate", "name" => name}, nil)
      :error -> {data, {:ok, "not active"}, []}
    end
  end

  # Plugin structures never have a source, so activating one schedules nothing.
  defp plugin_panel(data, name, values, source) do
    case panel_action(data, %{"action" => "activate", "name" => name}, source) do
      {data, {:ok, _}, []} when map_size(values) > 0 ->
        set_panel(data, name, values, source, "plugin")

      result ->
        result
    end
  end

  # `role` is `"model"` for the panel tool and `"plugin"` for `Yach.UI.panel/3`.
  defp set_panel(data, name, values, by, role) do
    with {:ok, panel} <- find_panel(data, name),
         :ok <- may_write(panel, role),
         {:ok, panel} <- Panel.set(panel, values, by) do
      {put_panel(data, panel), {:ok, Panel.describe(panel)}, []}
    else
      :error -> {data, {:error, ~s(panel "#{name}" is not active; activate it first)}, []}
      {:error, _reason} = error -> {data, error, []}
    end
  end

  # Stored structures carry no writers and belong to the model.
  defp may_write(%{"name" => name, "structure" => %{"writers" => writers}}, role)
       when writers not in [role, "both"] do
    owner = if writers == "plugin", do: "its plugin", else: "the model"
    {:error, "panel #{name} is written by #{owner} only"}
  end

  defp may_write(_panel, _role), do: :ok

  # Active panels of plugins that are not ready move to `hidden_panels`: no
  # widget, not listed, not writable, still stored. They come back with their
  # values once the plugin is ready, in this run or after a restart.
  defp sync_plugin_panels(%{session: %{parent_session_id: nil}} = data) do
    ready = for %{status: :ready, id: id} <- Yach.Plugins.list(data.session.cwd), do: id

    {shown, hidden} =
      Enum.split_with(
        data.panels ++ data.hidden_panels,
        &(&1["structure"]["plugin"] in [nil | ready])
      )

    data =
      Enum.reduce(
        data.panels -- shown,
        data,
        &put_widget(&2, "core", "panel:" <> &1["name"], nil)
      )

    data =
      Enum.reduce(
        shown -- data.panels,
        data,
        &put_widget(&2, "core", "panel:" <> &1["name"], [Panel.widget_line(&1)])
      )

    %{data | panels: shown, hidden_panels: hidden}
  end

  defp sync_plugin_panels(data), do: data

  defp find_panel(data, name) do
    case Enum.find(data.panels, &(&1["name"] == name)) do
      nil -> :error
      panel -> {:ok, panel}
    end
  end

  # Replaces the panel in place or appends it, writes its row and pushes its
  # widget line.
  defp put_panel(data, %{"name" => name} = panel) do
    {panels, position} =
      case Enum.find_index(data.panels, &(&1["name"] == name)) do
        nil -> {data.panels ++ [panel], length(data.panels) + 1}
        index -> {List.replace_at(data.panels, index, panel), index + 1}
      end

    persist_panel(data.session.id, panel, position)
    data = put_widget(data, "core", "panel:" <> name, [Panel.widget_line(panel)])
    # A plugin may activate again before its hidden copy comes back.
    %{
      data
      | panels: panels,
        hidden_panels: Enum.reject(data.hidden_panels, &(&1["name"] == name))
    }
  end

  defp persist_panel(session_id, panel, position) do
    {:ok, _row} =
      Store.upsert_session_panel(%{
        session_id: session_id,
        name: panel["name"],
        position: position,
        structure: panel["structure"],
        values: panel["values"],
        updated_by: panel["updated_by"]
      })

    :ok
  end

  defp panel_widget(widgets, panel),
    do: Map.put(widgets, {"core", "panel:" <> panel["name"]}, [Panel.widget_line(panel)])

  defp restore_panels(session_id),
    do: session_id |> Store.list_session_panels() |> Enum.map(&Panel.from_row/1)

  defp activate_source(data, name) do
    {:ok, panel} = find_panel(data, name)
    {data, actions} = schedule_source(data, panel, true)
    {:ok, panel} = find_panel(data, name)
    {data, {:ok, Panel.describe(panel)}, actions}
  end

  # A granted source runs at once, clearing a stale status; otherwise it asks
  # when `prompt?`, or shows "not approved".
  defp schedule_source(data, %{"structure" => %{"source" => _} = structure} = panel, prompt?) do
    case ensure_grant(data, panel, :source, Panel.source_call(structure), prompt?) do
      {:granted, data} ->
        data = if panel["source_status"], do: put_status(data, panel["name"], nil), else: data
        {data, [{{:timeout, {:panel, panel["name"]}}, 0, :tick}]}

      {_awaiting_or_denied, data} ->
        {data, []}
    end
  end

  defp schedule_source(data, _panel, _prompt?), do: {data, []}

  # One action per panel at a time, from its request until its run finishes.
  defp run_action(data, name, action) do
    kind = {:action, action}

    with {:ok, panel} <- find_panel(data, name),
         {:ok, call} <- action_call(panel["structure"], action),
         :ok <- action_idle(data, panel),
         {:granted, data} <- ensure_grant(data, panel, kind, call, true) do
      {data, actions} = start_panel_run(data, name, kind, call, data.tool_timeout)
      {data, :ok, actions}
    else
      :error ->
        {data, {:error, ~s(panel "#{name}" is not active)}, []}

      {:error, _reason} = error ->
        {data, error, []}

      {:awaiting, data} ->
        {data, :ok, []}

      {:denied, data} ->
        {data, {:error, ~s(action "#{action}" is no longer defined; re-activate panel "#{name}")},
         []}
    end
  end

  defp action_call(structure, action) do
    case Enum.find(Map.get(structure, "actions", []), &(&1["name"] == action)) do
      nil -> {:error, ~s(no action "#{action}")}
      defined -> {:ok, Map.take(defined, ["tool", "arguments"])}
    end
  end

  defp action_idle(_data, %{"action_ref" => _ref}), do: {:error, "action awaiting approval"}

  defp action_idle(data, %{"name" => name}) do
    if Enum.any?(data.panel_runs, &match?({_ref, %{name: ^name, kind: {:action, _}}}, &1)),
      do: {:error, "action already running"},
      else: :ok
  end

  # A source must still be the visible structure's source; an action call must
  # still be the visible action of the same name.
  defp defined?(cwd, name, kind, %{} = call) do
    case Yach.Panels.fetch(cwd, name) do
      {:ok, structure} -> defined_call(structure, kind) === {:ok, call}
      :error -> false
    end
  end

  defp defined_call(structure, :source), do: {:ok, Panel.source_call(structure)}
  defp defined_call(structure, {:action, action}), do: action_call(structure, action)

  # The visible structure must still define the active call, even in yolo.
  # Outside yolo, the call also needs a grant. Only a source shows its
  # approval in `source_status`; an action keeps its pending request in
  # `action_ref`. A crashed dialog still answers, releasing the request.
  defp ensure_grant(data, panel, kind, call, prompt?) do
    name = panel["name"]

    cond do
      not defined?(data.session.cwd, name, kind, call) ->
        {:denied, not_approved(data, name, kind)}

      effective_mode(data.session) == :yolo ->
        {:granted, data}

      Yach.Panels.granted?(data.session.cwd, name, grant_kind(kind), call) ->
        {:granted, data}

      not prompt? ->
        {:denied, not_approved(data, name, kind)}

      true ->
        context = tool_context(data, 120_000)
        prompt = approval_prompt(panel, kind, call)
        ref = make_ref()
        server = self()
        if kind == :source, do: stop_dialogs(data, panel, ["approval_pid"])

        {:ok, pid} =
          Task.Supervisor.start_child(data.tasks, fn ->
            options = [%{label: "Approve"}, %{label: "Deny"}]

            answer =
              try do
                Yach.UI.select(context, prompt, options, timeout: 120_000)
              catch
                _class, reason -> {:error, reason}
              end

            send(server, {:panel_approval, name, kind, ref, answer})
          end)

        panel =
          if kind == :source,
            do:
              Map.merge(panel, %{
                "source_status" => "awaiting approval",
                "approval_ref" => ref,
                "approval_pid" => pid
              }),
            else: Map.merge(panel, %{"action_ref" => ref, "action_pid" => pid})

        {:awaiting, put_panel(data, panel)}
    end
  end

  # Killing a dialog task closes its client request through the caller monitor.
  defp stop_dialogs(data, panel, keys) do
    for {_key, pid} <- Map.take(panel, keys),
        do: Task.Supervisor.terminate_child(data.tasks, pid)
  end

  defp grant_kind(:source), do: "source"
  defp grant_kind({:action, _action}), do: "action"

  defp not_approved(data, name, :source), do: put_status(data, name, "not approved")
  defp not_approved(data, _name, {:action, _action}), do: data

  # Shows the exact call, never clipped: the user approves what will run.
  defp approval_prompt(%{"structure" => structure}, :source, call) do
    """
    Panel "#{structure["title"]}" wants to refresh its fields every \
    #{structure["source"]["interval"]}s with this tool call:

    tool: #{call["tool"]}
    arguments:
    #{JSON.encode!(call["arguments"])}
    """
  end

  defp approval_prompt(%{"structure" => structure}, {:action, action}, call) do
    label = Enum.find(structure["actions"], &(&1["name"] == action))["label"]

    """
    Panel "#{structure["title"]}" wants to run its action "#{label}" \
    with this tool call:

    tool: #{call["tool"]}
    arguments:
    #{JSON.encode!(call["arguments"])}
    """
  end

  # Runs `call` through the tool pipeline in a task, outside turn state:
  # never in `pending`, never in history. A background job would outlive the
  # panel and report to the model, so it is refused; an action's refusal
  # finishes like any failed action.
  defp start_panel_run(data, name, kind, %{"arguments" => %{"background" => bg}}, _timeout)
       when bg not in [nil, false] do
    reason = "panel runs cannot run in the background"

    case kind do
      :source -> {put_status(data, name, "error: " <> reason), []}
      {:action, _action} -> finish_run(data, name, kind, {:error, reason})
    end
  end

  defp start_panel_run(data, name, kind, %{"tool" => tool, "arguments" => args}, timeout) do
    id = "panel:#{name}:#{System.unique_integer([:positive])}"
    call = %Sycophant.ToolCall{id: id, name: tool, arguments: args}
    run = if kind == :source, do: :source, else: :action
    context = data |> tool_context(timeout) |> Map.put(:panel_run, run)
    session = data.session

    task =
      Task.Supervisor.async_nolink(data.tasks, fn ->
        case Yach.Plugins.snapshot(session.cwd) do
          {:ok, snapshot} ->
            run_tool(call, put_panel_digest(context, call, snapshot), snapshot, session)

          {:error, error} ->
            {{:error, error}, %{policy: "unavailable", hook_id: nil}}
        end
      end)

    runs = Map.put(data.panel_runs, task.ref, %{name: name, kind: kind, pid: task.pid})
    {%{data | panel_runs: runs}, [{{:timeout, {:panel_run, task.ref}}, timeout, :kill}]}
  end

  # The digest of the approved call as `Proxy.resolve/2` rewrites it, which
  # `Yach.Permissions` compares with the final call so a hook rewrite voids
  # the grant. An unresolvable call fails when `run_tool/4` resolves it.
  defp put_panel_digest(context, call, snapshot) do
    case Proxy.resolve(call, snapshot) do
      {:ok, resolved, _entry} ->
        digest = Panel.digest(%{"tool" => resolved.name, "arguments" => resolved.arguments})
        Map.put(context, :panel_digest, digest)

      {:error, _error} ->
        context
    end
  end

  # Values are kept on any failure; the next tick follows the finished run,
  # so runs never overlap.
  defp finish_panel_run(data, ref, result) do
    {%{name: name, kind: kind}, runs} = Map.pop!(data.panel_runs, ref)
    {data, actions} = finish_run(%{data | panel_runs: runs}, name, kind, result)
    {:keep_state, data, [{{:timeout, {:panel_run, ref}}, :cancel} | actions]}
  end

  defp finish_run(data, name, :source, result) do
    data =
      with {:ok, panel} <- find_panel(data, name),
           {:ok, text} <- source_text(result),
           {:ok, panel} <- Panel.apply_output(panel, text) do
        put_panel(data, Map.delete(panel, "source_status"))
      else
        :error -> data
        {:error, reason} -> put_status(data, name, "error: " <> error_text(reason))
      end

    case find_panel(data, name) do
      {:ok, %{"structure" => %{"source" => %{"interval" => interval}}}} ->
        {data, [{{:timeout, {:panel, name}}, data.panel_interval_ms || interval * 1_000, :tick}]}

      :error ->
        {data, []}
    end
  end

  # A success clears an error and an error shows, unless the source waits on
  # an approval: then its status and schedule stay and an error is a notice.
  # A live source refreshes at once; when its run is in flight, the tick finds
  # it running and skips.
  defp finish_run(data, name, {:action, action}, result) do
    case find_panel(data, name) do
      {:ok, panel} -> finish_action(data, name, action, panel, result)
      :error -> {data, []}
    end
  end

  defp finish_action(data, name, action, panel, result) do
    {panel, status} =
      case action_output(panel, result) do
        {:ok, panel} -> {panel, nil}
        {:error, reason} -> {panel, "error: " <> error_text(reason)}
      end

    if panel["source_status"] in ["awaiting approval", "not approved"] do
      if status,
        do: broadcast(data, :ui_notify, %{text: ~s(panel "#{name}" action "#{action}" #{status})})

      {put_panel(data, panel), []}
    else
      refresh =
        if panel["structure"]["source"],
          do: [{{:timeout, {:panel, name}}, 0, :tick}],
          else: []

      {put_panel(data, Map.put(panel, "source_status", status)), refresh}
    end
  end

  # Output that is not a JSON object is a plain success and changes nothing.
  defp action_output(panel, result) do
    with {:ok, text} <- source_text(result),
         :ok <- exit_status(text) do
      case JSON.decode(text) do
        {:ok, values} when is_map(values) -> Panel.set(panel, values, "action")
        _not_an_object -> {:ok, panel}
      end
    end
  end

  # The bash tool reports a nonzero exit as success text ending in its marker.
  defp exit_status(text) do
    case Regex.run(~r/\n\[exit (\d+)\]\z/, text) do
      [_marker, code] -> {:error, "exit " <> code}
      nil -> :ok
    end
  end

  defp source_text({:ok, text}) when is_binary(text), do: {:ok, text}
  defp source_text({:ok, text, _images}) when is_binary(text), do: {:ok, text}
  defp source_text({:error, error}), do: {:error, error}

  # Kills the panel's runs and returns the actions cancelling their kill timers.
  defp stop_panel_runs(data, name) do
    {stopped, runs} = Map.split_with(data.panel_runs, fn {_ref, run} -> run.name == name end)

    cancels =
      for {ref, run} <- stopped do
        Task.Supervisor.terminate_child(data.tasks, run.pid)
        Process.demonitor(ref, [:flush])
        {{:timeout, {:panel_run, ref}}, :cancel}
      end

    {%{data | panel_runs: runs}, cancels}
  end

  defp put_status(data, name, status) do
    case find_panel(data, name) do
      {:ok, panel} -> put_panel(data, Map.put(panel, "source_status", status))
      :error -> data
    end
  end

  # Polling costs one process spawn per repository, so it only runs while a
  # client is attached and never overlaps a previous poll.
  defp poll_vcs(%{clients: []} = data), do: data
  defp poll_vcs(%{vcs_task: task} = data) when task != nil, do: data

  defp poll_vcs(data) do
    cwd = data.session.cwd
    task = Task.Supervisor.async_nolink(data.tasks, fn -> Yach.VCS.read(cwd) end)
    %{data | vcs_task: {task.ref, task.pid}}
  end

  defp apply_vcs(data, vcs) do
    if vcs == data.vcs do
      data
    else
      data = put_segment(%{data | vcs: vcs}, "core", "vcs", vcs_segment(vcs))
      broadcast(data, :vcs_changed, %{vcs: vcs})
      data
    end
  end

  defp apply_jobs_segment(data) do
    segment =
      case map_size(data.jobs) do
        0 -> nil
        n -> %{text: "jobs #{n}", color: :cyan, align: :left, priority: @jobs_priority}
      end

    put_segment(data, "core", "jobs", segment)
  end

  # Sets or, with nil, clears a status segment and tells clients when it changed.
  defp put_segment(data, source, key, segment) do
    if Map.get(data.segments, {source, key}) == segment do
      data
    else
      broadcast(data, :ui_segment, %{source: source, key: key, segment: segment})

      segments =
        if segment,
          do: Map.put(data.segments, {source, key}, segment),
          else: Map.delete(data.segments, {source, key})

      %{data | segments: segments}
    end
  end

  # Keepalive pings are aborted before the provider reports usage.
  defp usage_attribution(:keepalive, _context), do: nil

  defp usage_attribution(kind, context),
    do: %{kind: kind, session_id: context.session_id, cwd: context.cwd}

  # After a completed root turn, opens the keepalive window and schedules the
  # first ping. Agents and providers with configured retention are not pinged.
  defp arm_keepalive(%{session: %{parent_session_id: nil, model: model}} = data) do
    data = %{data | keepalive_until: Keepalive.window_end(model, now_ms())}
    {data, next_ping(data)}
  end

  defp arm_keepalive(data), do: {data, []}

  defp next_ping(data),
    do: Keepalive.next_ping(data.session.model, data.keepalive_until, now_ms())

  defp now_ms, do: System.monotonic_time(:millisecond)

  # Replays the turn's exact prefix plus one unpersisted user message, so the
  # provider reads the cached prefix and resets its TTL. The message is unique
  # per ping: a repeated one would hit the previous ping's cache entry and
  # leave the turn's own entry to expire. The first streamed chunk means the
  # prefix was read; the task is then killed.
  defp start_ping(data) do
    server = self()
    stream_ref = make_ref()
    rows = Compaction.model_view(data.history)
    session = data.session
    context = request_context(session, server)
    stream = fn _chunk -> send(server, {:keepalive_chunk, stream_ref}) end

    opts = [
      effort: effort(session),
      kind: :keepalive,
      extra: [
        Sycophant.Message.user("Keepalive #{System.unique_integer([:positive])}. Reply with OK.")
      ]
    ]

    task =
      Task.Supervisor.async_nolink(data.tasks, fn ->
        prepare_request(session, rows, session.model, stream, context, opts)
      end)

    %{data | keepalive: %{ref: task.ref, pid: task.pid, stream_ref: stream_ref}}
  end

  defp ping_succeeded(data) do
    data = kill_ping(data)
    {data, cache_actions} = touch_cache(data)
    {:keep_state, data, cache_actions ++ next_ping(data)}
  end

  # A ping that fails before streaming ends keepalive until the next turn.
  defp ping_failed(data), do: %{kill_ping(data) | keepalive_until: nil}

  defp stop_keepalive(data),
    do: {%{kill_ping(data) | keepalive_until: nil}, [{{:timeout, :keepalive}, :cancel}]}

  defp kill_ping(%{keepalive: nil} = data), do: data

  defp kill_ping(%{keepalive: %{ref: ref, pid: pid}} = data) do
    Task.Supervisor.terminate_child(data.tasks, pid)
    Process.demonitor(ref, [:flush])
    %{data | keepalive: nil}
  end

  # Marks the prompt cache warm and schedules the estimated expiry, after each
  # successful model response. Re-arming replaces a pending expiry, which then
  # fires in any state. A nil TTL means caching is off: no indicator.
  defp touch_cache(data) do
    case Keepalive.cache_expiry(data.session.model) do
      nil -> {data, []}
      expiry -> {apply_cache_segment(data, :warm), [expiry]}
    end
  end

  defp apply_cache_segment(data, state) do
    {text, color} =
      if state == :warm, do: {"cache warm", :green}, else: {"cache cold", :dark_gray}

    put_segment(data, "core", "cache", %{
      text: text,
      color: color,
      align: :left,
      priority: @cache_priority
    })
  end

  defp hold_job_notice(data, job) do
    {data, actions} = interrupt_children(data, job.id, [])
    {nested_calls, nested_audit} = Map.pop(data.nested_audit, job.id, {[], 0})

    data = %{
      data
      | notices: [job_notice(job, nested_calls) | data.notices],
        jobs: Map.delete(data.jobs, job.id),
        nested_audit: nested_audit
    }

    {data |> save_pending() |> apply_jobs_segment(), actions}
  end

  defp job_notice(job, nested_calls) do
    status = Jobs.status_text(job.status)
    truncated = if job.truncated?, do: "[output truncated]\n", else: ""

    output = Output.tail(job.output)
    text = "[job #{job.id} finished: #{status}]\n" <> truncated <> output
    meta = %{"id" => job.id, "kind" => Atom.to_string(job.kind), "status" => status}
    notice = %{Sycophant.Message.user(text) | metadata: %{"job" => meta}}

    if job.kind == :codemode,
      do: put_codemode_audit(notice, nested_calls, output),
      else: notice
  end

  defp agent_notice(%{handle: handle, status: status, text: text}) do
    status = Atom.to_string(status)
    meta = %{"agent_result" => %{"handle" => handle, "status" => status}}
    %{Sycophant.Message.user("[#{handle} finished: #{status}]\n" <> text) | metadata: meta}
  end

  defp message_notice(%{from: from, text: text, hop: hop, wake: wake}) do
    prefix = if wake, do: "message", else: "team post"
    meta = %{"agent_message" => %{"from" => from, "hop" => hop, "channel" => not wake}}
    %{Sycophant.Message.user("[#{prefix} from #{from}]\n#{text}") | metadata: meta}
  end

  defp put_codemode_audit(message, {calls, bytes}, output) do
    sizes = %{"nested_bytes" => bytes, "output_bytes" => byte_size(output)}
    meta = Map.put(message.metadata, "codemode", sizes)
    meta = if calls == [], do: meta, else: Map.put(meta, "nested_calls", Enum.reverse(calls))
    %{message | metadata: meta}
  end

  defp vcs_segment(vcs) do
    case Yach.VCS.badge(vcs) do
      {text, color} -> %{text: text, color: color, align: :left, priority: @vcs_priority}
      nil -> nil
    end
  end

  # Listeners seen for the first time (a plugin that became ready, or a new
  # node after a restart) get session_started, so they can set their segments.
  defp refresh_listeners(data) do
    listeners = Yach.Plugins.listeners(data.session.cwd)
    added = Yach.Listeners.added(data.listeners, listeners)
    payload = %{"recovered" => data.history != []}

    Yach.Listeners.notify(added, "session_started", payload, listener_context(data), data.tasks)
    %{data | listeners: listeners}
  end

  defp notify(data, event, payload),
    do: Yach.Listeners.notify(data.listeners, event, payload, listener_context(data), data.tasks)

  # Dialogs open on the root's server, whose client sees the whole team; a
  # session whose root is not running asks its own clients.
  defp ui_server(session), do: Registry.whereis({:server, session.team_id}) || self()

  defp listener_context(data) do
    %{
      session_id: data.session.id,
      cwd: data.session.cwd,
      server: self(),
      model: data.session.model
    }
  end

  defp tool_finished(data, call, result) do
    broadcast(data, :tool_call_finished, %{tool_call: call, result: result})

    notify(data, "tool_call_finished", %{
      "tool" => call.name,
      "call_id" => call.id,
      "ok" => match?({:ok, _}, result)
    })
  end

  defp turn_payload(data, outcome) do
    usage =
      Enum.find_value(Enum.reverse(data.history), %{}, fn row ->
        row.message.role == :assistant && row.message.metadata["usage"]
      end)

    %{
      "turn_id" => data.turn_id,
      "outcome" => Atom.to_string(outcome),
      "model" => data.session.model,
      "usage" => usage,
      "context_tokens" => Compaction.context_size(data.history, data.session.model)
    }
  end

  # Plugins can call the server directly, so the shape is checked here too;
  # control characters (ESC included) become spaces so text cannot drive the
  # terminal, and empty text removes the segment.
  defp sanitize_segment(nil), do: nil

  defp sanitize_segment(%{text: text, color: color, align: align, priority: priority})
       when is_binary(text) and (is_nil(color) or color in @segment_colors) and
              align in [:left, :right] and is_integer(priority) do
    if String.valid?(text) do
      case text |> String.replace(~r/[[:cntrl:]]/u, " ") |> String.trim() do
        "" -> nil
        text -> %{text: cap(text), color: color, align: align, priority: priority}
      end
    else
      :invalid
    end
  end

  defp sanitize_segment(_segment), do: :invalid

  defp cap(text) do
    if String.length(text) > @segment_max,
      do: String.slice(text, 0, @segment_max - 1) <> "\u2026",
      else: text
  end

  # Portable hooks run in tasks, never in this process: a handler may call
  # back into the session (UI dialogs, history), which would deadlock here.
  defp hook_context(%{session: session} = data) do
    agent =
      if session.parent_session_id,
        do: %{agent_id: session.handle, agent_type: session.agent},
        else: %{}

    Map.merge(agent, %{
      session_id: session.id,
      cwd: session.cwd,
      model: session.model,
      mode: effective_mode(session),
      server: self(),
      ui_server: ui_server(session),
      hook_tasks: data.tasks,
      portable_hooks: data.portable
    })
  end

  defp fire(data, event, fields, matcher \\ nil) do
    if PortableHooks.active?(data.portable, event) do
      config = data.portable
      context = hook_context(data)

      Task.Supervisor.start_child(data.tasks, fn ->
        config |> PortableHooks.run(event, fields, context, matcher) |> offer(context)
      end)
    end

    :ok
  end

  # From a task: context goes before the next model request, and
  # `continue: false` ends the turn once the running step finishes. Panel runs
  # are not part of a turn, so both are dropped for them.
  defp offer(result, %{panel_run: run}) when run != nil, do: result

  defp offer(result, %{server: server}) do
    if result.contexts != [], do: GenServer.cast(server, {:hook_context, result.contexts})

    if not result.continue?,
      do: GenServer.cast(server, {:hook_halt, result.reason || "stopped by a hook"})

    result
  end

  defp blocked?(result), do: result.decision in [:block, :deny] or not result.continue?

  defp gate(data, step, event, fields, matcher) do
    config = data.portable
    context = hook_context(data)
    gate_task(data, step, fn -> PortableHooks.run(config, event, fields, context, matcher) end)
  end

  defp gate_task(data, step, fun) do
    task = Task.Supervisor.async_nolink(data.tasks, fun)
    %{data | gate: %{ref: task.ref, pid: task.pid, step: step}}
  end

  defp kill_gate(%{gate: nil} = data), do: data

  defp kill_gate(%{gate: %{ref: ref, pid: pid}} = data) do
    Task.Supervisor.terminate_child(data.tasks, pid)
    Process.demonitor(ref, [:flush])
    %{data | gate: nil}
  end

  defp submit(data, {id, text}, actions) do
    case Map.pop(data.gated, id) do
      {contexts, gated} when is_list(contexts) ->
        %{data | gated: gated}
        |> persist_prompt(text)
        |> persist_contexts(contexts)
        |> next_request(actions)

      {nil, _gated} ->
        if PortableHooks.active?(data.portable, "UserPromptSubmit") do
          data = gate(data, {:prompt, text}, "UserPromptSubmit", %{"prompt" => text}, nil)
          {:next_state, :generating, data, actions}
        else
          data |> persist_prompt(text) |> next_request(actions)
        end
    end
  end

  # Prompts queued during a turn pass UserPromptSubmit before they join the
  # history; `then` says how to continue once they have.
  defp gate_queue(data, then) do
    entries =
      for {id, _text} = entry <- :queue.to_list(data.queue),
          not is_map_key(data.gated, id),
          do: entry

    if entries != [] and PortableHooks.active?(data.portable, "UserPromptSubmit") do
      config = data.portable
      context = hook_context(data)
      run = fn -> Enum.map(entries, &run_prompt(config, &1, context)) end
      {:gated, gate_task(data, {:queued, entries, then}, run)}
    else
      :ok
    end
  end

  defp run_prompt(config, {_id, text}, context),
    do: PortableHooks.run(config, "UserPromptSubmit", %{"prompt" => text}, context, nil)

  defp gated(data, {:prompt, text}, result) do
    if blocked?(result) do
      reason = result.reason || "blocked by a UserPromptSubmit hook"
      error = %Yach.Error.Hook.Denied{hook_id: "UserPromptSubmit", reason: reason}
      broadcast(data, :error, %{error: error})
      {:next_state, :idle, data, [{:next_event, :internal, {:turn_finished, :error}}]}
    else
      data |> persist_prompt(text) |> persist_contexts(result.contexts) |> next_request()
    end
  end

  defp gated(data, {:queued, entries, then}, results) do
    data =
      entries
      |> Enum.zip(results)
      |> Enum.reduce(data, fn {{id, _text}, result}, acc ->
        if blocked?(result) do
          reason = result.reason || "blocked by a UserPromptSubmit hook"
          broadcast(acc, :prompt_dequeued, %{prompt_id: id, reason: :removed})
          broadcast(acc, :ui_notify, %{text: "prompt blocked: " <> reason})
          %{acc | queue: :queue.delete_with(fn {queued, _} -> queued == id end, acc.queue)}
        else
          %{acc | gated: Map.put(acc.gated, id, result.contexts)}
        end
      end)
      |> save_pending()

    case then do
      :next -> next_request(data)
      :resume -> resume(data, :request)
    end
  end

  defp gated(data, :stop, result) do
    if result.decision in [:block, :deny] and result.continue? do
      reason = result.reason || "a Stop hook asked to keep going"

      %{data | stop_hooks: data.stop_hooks + 1}
      |> persist_contexts(result.contexts ++ [reason])
      |> next_request()
    else
      {state, data, actions} =
        finish_completed(%{data | hook_context: data.hook_context ++ result.contexts})

      {:next_state, state, data, actions}
    end
  end

  defp gated(data, :batch, result) do
    feedback =
      if result.decision in [:block, :deny],
        do: [result.reason || "a PostToolBatch hook objected"],
        else: []

    data = %{data | hook_context: data.hook_context ++ result.contexts ++ feedback}

    if result.continue?,
      do: next_request(data),
      else: halt_turn(%{data | halt: result.reason || "stopped by a hook"}, [])
  end

  defp halt_turn(data, actions) do
    broadcast(data, :ui_notify, %{text: "turn stopped by a hook: " <> data.halt})

    {:next_state, :idle, data,
     actions ++ [{:next_event, :internal, {:turn_finished, :completed}}]}
  end

  defp stop_or_finish(data, assistant) do
    {event, matcher} =
      if data.session.parent_session_id,
        do: {"SubagentStop", data.session.agent},
        else: {"Stop", nil}

    if data.stop_hooks < @stop_hook_limit and PortableHooks.active?(data.portable, event) do
      fields = %{
        "stop_hook_active" => data.stop_hooks > 0,
        "last_assistant_message" => text_of(assistant)
      }

      {:generating, gate(data, :stop, event, fields, matcher), []}
    else
      finish_completed(data)
    end
  end

  defp finish_completed(data) do
    {data, keepalive} = arm_keepalive(data)
    {:idle, data, [{:next_event, :internal, {:turn_finished, :completed}} | keepalive]}
  end

  defp text_of(%Sycophant.Message{content: text}) when is_binary(text), do: text

  defp text_of(%Sycophant.Message{content: parts}) when is_list(parts),
    do:
      Enum.map_join(
        parts,
        &if(is_struct(&1, Sycophant.Message.Content.Text), do: &1.text, else: "")
      )

  defp text_of(_message), do: ""

  defp last_assistant_text(data) do
    Enum.find_value(Enum.reverse(data.history), "", fn row ->
      row.message.role == :assistant && text_of(row.message)
    end)
  end

  defp failure(%Yach.Error.Provider.RequestFailed{cause: cause} = error),
    do: %{"error" => failure_type(cause), "error_details" => Exception.message(error)}

  defp failure(error), do: %{"error" => "unknown", "error_details" => error_text(error)}

  defp failure_type(%Sycophant.Error.Provider.RateLimited{}), do: "rate_limit"
  defp failure_type(%Sycophant.Error.Provider.AuthenticationFailed{}), do: "authentication_failed"
  defp failure_type(%Sycophant.Error.Provider.ServerError{}), do: "server_error"
  defp failure_type(_cause), do: "unknown"

  defp stop_failure(data),
    do: Map.put(data.turn_error, "last_assistant_message", last_assistant_text(data))

  defp error_text(error) when is_exception(error), do: Exception.message(error)
  defp error_text(error) when is_binary(error), do: error
  defp error_text(error), do: inspect(error)

  defp compact_trigger(:manual), do: "manual"
  defp compact_trigger(_reason), do: "auto"

  defp pre_compact(reason, payload, %{portable_hooks: config} = context) do
    trigger = compact_trigger(reason)

    with true <- PortableHooks.active?(config, "PreCompact"),
         fields = %{"trigger" => trigger, "custom_instructions" => payload["instructions"] || ""},
         result = PortableHooks.run(config, "PreCompact", fields, context, trigger),
         true <- blocked?(result) do
      reason = result.reason || "blocked by a PreCompact hook"
      {:error, %Yach.Error.Hook.Denied{hook_id: "PreCompact", reason: reason}}
    else
      false -> :ok
    end
  end

  defp tool_hook_budget(%{portable: config}) do
    post =
      max(
        PortableHooks.budget(config, "PostToolUse"),
        PortableHooks.budget(config, "PostToolUseFailure")
      )

    PortableHooks.budget(config, "PreToolUse") + PortableHooks.budget(config, "PermissionRequest") +
      post
  end

  defp tool_fields(call),
    do: %{"tool_name" => call.name, "tool_input" => call.arguments, "tool_use_id" => call.id}

  defp pre_tool(call, entry, snapshot, %{portable_hooks: config} = context) do
    if PortableHooks.active?(config, "PreToolUse") do
      config
      |> PortableHooks.run("PreToolUse", tool_fields(call), context, nil)
      |> offer(context)
      |> apply_pre_tool(call, entry, snapshot.safety, context)
    else
      {:ok, call, context}
    end
  end

  defp apply_pre_tool(%{decision: decision} = result, _call, _entry, _safety?, _context)
       when decision in [:deny, :block] do
    reason = result.reason || "blocked by a PreToolUse hook"
    {:error, %Yach.Error.Hook.Denied{hook_id: "PreToolUse", reason: reason}}
  end

  defp apply_pre_tool(result, call, entry, safety?, context) do
    with {:ok, call} <- updated_call(call, entry, result.updated_input),
         do: ask_tool(call, result, safety?, context)
  end

  defp updated_call(call, _entry, nil), do: {:ok, call}

  defp updated_call(call, entry, arguments) do
    with :ok <- Yach.Hooks.check_arguments(entry, arguments, "PreToolUse"),
         do: {:ok, %{call | arguments: arguments}}
  end

  # An `ask` never skips the permission check: with safety on it forces the
  # dialog inside `Yach.Permissions`, where a Cedar deny still wins; without
  # safety the dialog is asked here.
  defp ask_tool(_call, %{decision: :ask}, false, %{panel_run: :source}),
    do:
      {:error,
       %Yach.Error.Hook.Denied{
         hook_id: "PreToolUse",
         reason: "panel sources cannot ask; run it as an action or adjust the hook"
       }}

  defp ask_tool(call, %{decision: :ask} = result, safety?, context) do
    context = Map.put(context, :hook_ask, result.reason || "a PreToolUse hook asks first")

    if safety? do
      {:ok, call, context}
    else
      case Yach.Permissions.ask(call.name, call.arguments, context) do
        :ok ->
          {:ok, call, context}

        {:deny, reason} ->
          {:error, %Yach.Error.Hook.Denied{hook_id: "PreToolUse", reason: reason}}

        {:error, reason} ->
          {:error, %Yach.Error.Hook.Failed{hook_id: "PreToolUse", reason: reason}}
      end
    end
  end

  defp ask_tool(call, _result, _safety?, context), do: {:ok, call, context}

  defp post_tool(call, result, %{portable_hooks: config} = context) do
    {event, fields} =
      case result do
        {:error, error} ->
          {"PostToolUseFailure", Map.put(tool_fields(call), "error", error_text(error))}

        {:ok, text} ->
          {"PostToolUse", Map.put(tool_fields(call), "tool_response", text)}

        {:ok, text, _images} ->
          {"PostToolUse", Map.put(tool_fields(call), "tool_response", text)}
      end

    if PortableHooks.active?(config, event) do
      hook = PortableHooks.run(config, event, fields, context, nil)

      feedback =
        if hook.decision in [:block, :deny],
          do: [hook.reason || "a #{event} hook objected"],
          else: []

      offer(%{hook | contexts: hook.contexts ++ feedback}, context)
      replace_output(result, hook.updated_output)
    else
      result
    end
  end

  defp replace_output(result, nil), do: result
  defp replace_output({:error, _} = result, _output), do: result

  defp replace_output(result, output) when not is_binary(output),
    do: replace_output(result, JSON.encode!(output))

  defp replace_output({:ok, _text}, output), do: {:ok, output}
  defp replace_output({:ok, _text, images}, output), do: {:ok, output, images}

  defp batch_entry(call, {:ok, text}), do: Map.put(tool_fields(call), "tool_response", text)

  defp batch_entry(call, {:error, error}),
    do: Map.put(tool_fields(call), "error", error_text(error))

  defp broadcast(data, type, payload) do
    PubSub.broadcast(data.session.id, %Event{
      session_id: data.session.id,
      type: type,
      data: payload
    })
  end
end
