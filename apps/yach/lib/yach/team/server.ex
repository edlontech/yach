defmodule Yach.Team.Server do
  @moduledoc """
  Serializes one team's state: membership and handles, spawn admission,
  result routing, `wait` callers and cascading stop.

  Members are the team's session rows; the root is the operator session
  whose id is the `team_id`, at depth 1. `init` rebuilds members from
  `Yach.Store.list_team/1` and the running supervisors, so the process can
  crash and restart at any time. A stopped member whose session starts again
  casts `{:member_started, id}` and is tracked again, idle and not awaiting
  a result. It monitors each running member's
  `Yach.Session.Supervisor`, so only real stops cascade, and subscribes to
  each agent's events to follow its status and turns.

  A turn started by a task the team delivered (`awaiting?`) reports back
  when it finishes: the head message text, capped with
  `Output.tail/1`, goes to live `wait` callers or else to the
  parent's server as `{:agent, :result, result}`, never both. Stopping an
  agent with a task in flight reports it `:cancelled`, except to a parent
  stopped in the same cascade. An agent whose server restarts mid-task is
  reported `:failed` when it announces `:session_started`. The team stops when the root's supervisor
  goes down, after stopping every member deepest first.

  At most `generating` agents' model requests run at once: each request task
  calls `acquire_slot` and holds its slot until it exits, and waiting tasks
  are served in order. Slots are not rebuilt after a restart, so tasks
  holding one then briefly exceed the limit. The root never takes a slot.

  `send` delivers a direct message, which wakes its target, to any running
  member: a handle, `"root"` or the sender's parent. `post` delivers a
  non-waking post to every other running member, or, as the operator, to
  every running member. A message carries its sender's `turn_hop` plus one
  and is refused above `max_hops`; a sender gets `sends_per_turn` sends per
  turn, a post counting as one. Operator posts carry hop 0 and skip both
  guards. A member's `turn_hop` is the highest hop among the message notices
  it persisted in its current turn, read from its `:message` events and
  cleared by `:turn_started`; `:turn_finished` resets the send count. A
  session broadcasts a flushed notice's `:message` before it sends the model
  request whose tool call can message the team, so on one node the team has
  the hop before that send. These counters are in memory, so a team restart
  resets them. A
  message from a parent to its own child is a follow-up: the child is
  awaiting again, and its next result reports back like a task's.

  `cancel_descendants` cancels the live descendants' turns from tasks, so
  the team never waits on a session. Only the children of the cancelled
  session report their `:cancelled` results; deeper ones stay quiet, so no
  parent in the cascade starts a turn to read them. A member stays quiet
  until its next `:turn_finished` or `:turn_started`, so a cancel that ended
  no turn (its server restarted mid-turn) never silences a later one. The
  `:status_changed` to `:idle` cannot clear it: it precedes the cancelled
  turn's `:turn_finished`.

  The root's server gets the `agents` widget as `{:team, :widget, lines}`,
  one `%{handle, color, text}` line per live member, where `color` is the
  agent's `#rrggbb` color or nil and `text` is `<status> $<cost>`, or nil
  when none is left. Usage is kept in memory: seeded from `Yach.Usage.totals/1` when a
  member is tracked, then summed from its assistant `:message` events, so
  the team reads no usage rows on events. Statuses include the `:waiting_slot` and `:asking` labels, the latter
  from `:ui_request` events naming the member, so the team also follows the
  root's events.

  An agent idle for its `idle_timeout` with no background job running casts
  `{:idle_expired, id}`. The
  team then stops it and its descendants, unless it is no longer idle or a
  running descendant is busy: not idle, or awaiting a result.

  Limits come from `Yach.Team.limits/0`.
  Workspace isolation is not available yet, so an agent defined with
  `isolation: workspace` is refused before anything is created.
  """
  use GenServer, restart: :transient

  require Logger

  alias Yach.Error.Invalid.AgentLimit
  alias Yach.Error.Invalid.AgentNotFound
  alias Yach.Error.Invalid.SessionNotFound
  alias Yach.Event
  alias Yach.Session
  alias Yach.Session.Registry
  alias Yach.Store
  alias Yach.Tool.Output

  @statuses %{completed: :done, budget_exhausted: :partial, error: :failed, cancelled: :cancelled}

  @doc "Starts the team server, registered under `team_id`."
  def start_link(team_id),
    do: GenServer.start_link(__MODULE__, team_id, name: Registry.via({:team, team_id}))

  @impl true
  def init(team_id) do
    rows = Store.list_team(team_id)
    by_id = Map.new(rows, &{&1.id, &1})

    state = %{
      team_id: team_id,
      root_id: team_id,
      members: %{},
      order: [],
      handles: %{},
      counters: %{},
      waiters: %{},
      slots: %{},
      slot_queue: :queue.new(),
      asking: %{},
      quiet: MapSet.new(),
      widget: :unpushed,
      usage: %{},
      limits: Yach.Team.limits()
    }

    {:ok, rows |> Enum.reduce(state, &restore(&2, &1, depth(by_id, &1))) |> push_widget()}
  end

  # A member whose server is restarting comes back idle, so it counts as idle.
  # NOTE: awaiting? is rebuilt as "busy now", so an operator steer running at
  # restart reports to the parent, and a task that finished while the team was
  # down never does; persist the flag if that matters.
  defp restore(state, %{parent_session_id: nil} = row, 1) do
    sup = Registry.whereis({:supervisor, row.id})
    ref = sup && Process.monitor(sup)
    if sup, do: :ok = Session.subscribe(row.id)
    member = member(row, 1, ref, if(sup, do: :idle, else: :stopped))
    %{state | members: Map.put(state.members, row.id, member)}
  end

  defp restore(state, row, depth) do
    member =
      case Registry.whereis({:supervisor, row.id}) do
        nil ->
          member(row, depth, nil, :stopped)

        sup ->
          ref = Process.monitor(sup)
          :ok = Session.subscribe(row.id)

          status =
            case Session.status(row.id) do
              status when is_atom(status) -> status
              {:error, _not_running} -> :idle
            end

          %{member(row, depth, ref, status) | awaiting?: status != :idle}
      end

    add(state, member)
  end

  defp member(row, depth, ref, status) do
    %{
      session_id: row.id,
      handle: row.handle,
      agent: row.agent,
      color: row.agent_config["color"],
      parent_id: row.parent_session_id,
      depth: depth,
      sup_ref: ref,
      status: status,
      awaiting?: false,
      last_result: nil,
      delivered?: false,
      turn_hop: 0,
      sent_this_turn: 0
    }
  end

  defp add(state, member) do
    {n, ""} = member.handle |> String.replace_prefix(member.agent <> "-", "") |> Integer.parse()

    id = member.session_id

    %{
      state
      | members: Map.put(state.members, id, member),
        usage: Map.put(state.usage, id, Map.fetch!(Yach.Usage.totals([id]), id)),
        order: state.order ++ [member.session_id],
        handles: Map.put(state.handles, member.handle, member.session_id),
        counters: Map.update(state.counters, member.agent, n, &max(&1, n))
    }
  end

  defp depth(_by_id, %{parent_session_id: nil}), do: 1
  defp depth(by_id, row), do: 1 + depth(by_id, Map.fetch!(by_id, row.parent_session_id))

  @impl true
  def handle_call({:spawn, caller_id, name, task, context}, _from, state) do
    {:ok, caller} = Store.fetch_session(caller_id)
    depth = Map.fetch!(state.members, caller_id).depth + 1

    with {:ok, agent} <- fetch_agent(caller.cwd, name),
         :ok <- allowed(caller, name),
         :ok <- isolation(agent),
         :ok <- below(depth, state.limits.depth, :depth),
         :ok <- below(live_count(state) + 1, state.limits.live, :live) do
      n = Map.get(state.counters, name, 0) + 1
      handle = "#{name}-#{n}"
      # Taken before the insert, so a row left by a failed start never collides.
      state = put_in(state.counters[name], n)
      params = %{parent: caller, agent: agent, handle: handle, context: context}
      start_member(state, params, depth, task)
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:wait, caller_id, handles, timeout_ms}, from, state) do
    handles = Enum.uniq(handles)

    case Enum.reject(handles, &descendant_handle?(state, &1, caller_id)) do
      [unknown | _] ->
        {:reply, {:error, "unknown agent #{unknown}"}, state}

      [] ->
        members = Enum.map(handles, &state.members[state.handles[&1]])

        done = Enum.reject(members, & &1.awaiting?)
        results = Map.new(done, &{&1.handle, delivered(&1)})
        state = Enum.reduce(done, state, &put_in(&2.members[&1.session_id].delivered?, true))

        case Enum.reject(handles, &Map.has_key?(results, &1)) do
          [] ->
            {:reply, {:ok, Enum.map(handles, &results[&1])}, state}

          pending ->
            ref = make_ref()
            timer = Process.send_after(self(), {:wait_timeout, ref}, timeout_ms)
            waiter = %{from: from, handles: handles, pending: pending, results: results}
            {:noreply, put_in(state.waiters[ref], Map.put(waiter, :timer, timer))}
        end
    end
  end

  def handle_call({:stop, caller_id, handle}, _from, state) do
    if descendant_handle?(state, handle, caller_id) do
      id = state.handles[handle]
      state = stop_members(state, running_descendants(state, id) ++ [id])
      {:reply, :ok, push_widget(state)}
    else
      {:reply, {:error, :unknown}, state}
    end
  end

  def handle_call({:member_session, caller_id, handle}, _from, state) do
    if descendant_handle?(state, handle, caller_id),
      do: {:reply, {:ok, state.handles[handle]}, state},
      else: {:reply, {:error, "unknown agent #{handle}"}, state}
  end

  def handle_call({:roster, _caller_id}, _from, state) do
    roster =
      for id <- state.order, m = state.members[id] do
        %{
          handle: m.handle,
          session_id: id,
          agent: m.agent,
          color: m.color,
          parent:
            if(m.parent_id == state.root_id,
              do: :root,
              else: state.members[m.parent_id].handle
            ),
          status: label(state, m),
          usage: Map.fetch!(state.usage, id)
        }
      end

    {:reply, roster, state}
  end

  def handle_call({:send, from_id, to, text}, _from, state) do
    sender = Map.fetch!(state.members, from_id)

    with :ok <- filled(text),
         {:ok, hop} <- guard(state, sender),
         {:ok, target} <- target(state, sender, to),
         {:ok, pid} <- running(target) do
      send(pid, {:agent, :message, %{from: name(sender), text: text, hop: hop, wake: true}})
      state = count_send(state, from_id)
      {:reply, :ok, if(target.parent_id == from_id, do: follow_up(state, target), else: state)}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:post, from_id, text, as}, _from, state) do
    case filled(text) do
      :ok -> post(state, from_id, text, as)
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:acquire_slot, session_id}, {pid, _tag} = from, state) do
    ref = Process.monitor(pid)

    if map_size(state.slots) < state.limits.generating do
      {:reply, :ok, put_in(state.slots[pid], ref)}
    else
      queue = :queue.in({from, ref, session_id}, state.slot_queue)
      {:noreply, push_widget(%{state | slot_queue: queue})}
    end
  end

  @impl true
  def handle_cast({:cancel_descendants, caller_id}, state) do
    ids = running_descendants(state, caller_id)

    quiet =
      for id <- ids,
          m = state.members[id],
          m.awaiting? and m.parent_id != caller_id,
          into: state.quiet,
          do: id

    for id <- ids, do: Task.start(fn -> Session.cancel(id) end)
    {:noreply, %{state | quiet: quiet}}
  end

  # The topic is left subscribed when a member stops, so it is renewed rather
  # than doubled.
  def handle_cast({:member_started, id}, state) do
    with %{status: :stopped} = member <- state.members[id],
         sup when is_pid(sup) <- Registry.whereis({:supervisor, id}) do
      :ok = Session.unsubscribe(id)
      :ok = Session.subscribe(id)
      member = %{member | sup_ref: Process.monitor(sup), status: :idle, awaiting?: false}
      {:noreply, push_widget(put_in(state.members[id], member))}
    else
      _tracked_unknown_or_gone -> {:noreply, state}
    end
  end

  # Not retried when ignored: the agent re-arms when it next enters idle.
  def handle_cast({:idle_expired, id}, state) do
    with %{status: status} when status != :stopped <- state.members[id],
         true <- idle?(id),
         descendants = running_descendants(state, id),
         false <- Enum.any?(descendants, &busy?(state, &1)) do
      {:noreply, state |> stop_members(descendants ++ [id]) |> push_widget()}
    else
      _gone_or_busy -> {:noreply, state}
    end
  end

  @impl true
  def handle_info(%Event{type: :turn_finished, session_id: id, data: data}, state) do
    %{outcome: outcome, head_message_id: head} = data

    state = update_member(state, id, &%{&1 | sent_this_turn: 0})

    quiet? = outcome == :cancelled and MapSet.member?(state.quiet, id)
    state = %{state | quiet: MapSet.delete(state.quiet, id)}

    case state.members do
      %{^id => %{awaiting?: true, status: status} = m} when status != :stopped ->
        text = head |> final_text(outcome) |> Output.tail()

        result = %{
          handle: m.handle,
          status: Map.fetch!(@statuses, outcome),
          text: text,
          change: nil
        }

        {:noreply, report(state, id, result, not quiet?)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(%Event{type: :turn_started, session_id: id}, state) do
    state = update_member(state, id, &%{&1 | turn_hop: 0})
    {:noreply, %{state | quiet: MapSet.delete(state.quiet, id)}}
  end

  def handle_info(%Event{type: :status_changed, session_id: id}, %{root_id: id} = state),
    do: {:noreply, state}

  def handle_info(%Event{type: :session_started, session_id: id}, %{root_id: id} = state),
    do: {:noreply, push_widget(%{state | widget: :unpushed})}

  # A server restarted inside its running supervisor sends no :DOWN and never
  # finishes the turn it lost. A fresh spawn or resume is still idle here.
  def handle_info(%Event{type: :session_started, session_id: id}, state) do
    case state.members do
      %{^id => %{awaiting?: true, status: status} = m} when status not in [:idle, :stopped] ->
        result = %{
          handle: m.handle,
          status: :failed,
          text: "session restarted mid-task",
          change: nil
        }

        {:noreply, state |> report(id, result, true) |> push_widget()}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(%Event{type: :status_changed, session_id: id, data: %{status: status}}, state) do
    case state.members do
      %{^id => %{status: old}} when old != :stopped ->
        {:noreply, push_widget(put_in(state.members[id].status, status))}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(
        %Event{
          type: :message,
          session_id: id,
          data: %{message: %{message: %{metadata: %{"agent_message" => %{"hop" => hop}}}}}
        },
        state
      ) do
    {:noreply, update_member(state, id, &%{&1 | turn_hop: max(&1.turn_hop, hop)})}
  end

  def handle_info(%Event{type: :message, session_id: id, data: %{message: row}}, state)
      when is_map_key(state.usage, id) do
    case row.message do
      %{role: :assistant, metadata: %{"usage" => usage, "model" => model}}
      when is_binary(model) and map_size(usage) > 0 ->
        total = Yach.Usage.add(state.usage[id], Yach.Usage.call_total(model, usage))
        {:noreply, push_widget(put_in(state.usage[id], total))}

      _other ->
        {:noreply, state}
    end
  end

  def handle_info(%Event{type: :ui_request, data: %{request_id: request, agent: handle}}, state)
      when is_binary(handle) do
    case state.handles do
      %{^handle => id} -> {:noreply, push_widget(put_in(state.asking[request], id))}
      _ -> {:noreply, state}
    end
  end

  def handle_info(%Event{type: :ui_request_closed, data: %{request_id: request}}, state) do
    case Map.pop(state.asking, request) do
      {nil, _asking} -> {:noreply, state}
      {_id, asking} -> {:noreply, push_widget(%{state | asking: asking})}
    end
  end

  def handle_info(%Event{}, state), do: {:noreply, state}

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    queue = :queue.delete_with(fn {_from, queued, _id} -> queued == ref end, state.slot_queue)

    cond do
      state.slots[pid] == ref ->
        state = %{state | slots: Map.delete(state.slots, pid)}
        {:noreply, state |> grant_slots() |> push_widget()}

      queue != state.slot_queue ->
        {:noreply, push_widget(%{state | slot_queue: queue})}

      member = Enum.find(Map.values(state.members), &(&1.sup_ref == ref)) ->
        id = member.session_id
        state = stop_members(state, running_descendants(state, id) ++ [id])

        if id == state.root_id,
          do: {:stop, :normal, state},
          else: {:noreply, push_widget(state)}

      true ->
        {:noreply, state}
    end
  end

  def handle_info({:wait_timeout, ref}, state) do
    case Map.pop(state.waiters, ref) do
      {nil, _waiters} ->
        {:noreply, state}

      {waiter, waiters} ->
        reply = Enum.map(waiter.handles, &Map.get(waiter.results, &1, {:running, &1}))
        GenServer.reply(waiter.from, {:ok, reply})
        {:noreply, %{state | waiters: waiters}}
    end
  end

  defp update_member(state, id, fun) do
    case state.members do
      %{^id => member} -> put_in(state.members[id], fun.(member))
      _untracked -> state
    end
  end

  defp filled(text) do
    if String.trim(text) == "", do: {:error, "empty message"}, else: :ok
  end

  defp guard(state, sender) do
    hop = sender.turn_hop + 1

    cond do
      hop > state.limits.max_hops -> {:error, "loop guard: #{hop} hops"}
      sender.sent_this_turn >= state.limits.sends_per_turn -> {:error, "loop guard: send limit"}
      true -> {:ok, hop}
    end
  end

  defp target(state, sender, to) do
    id =
      case to do
        :parent -> sender.parent_id
        "root" -> state.root_id
        handle -> state.handles[handle]
      end

    cond do
      to == :parent and id == nil -> {:error, "root has no parent"}
      id == nil -> {:error, "unknown agent #{to}"}
      id == sender.session_id -> {:error, "cannot message yourself"}
      true -> {:ok, Map.fetch!(state.members, id)}
    end
  end

  defp running(member) do
    case Registry.whereis({:server, member.session_id}) do
      nil -> {:error, "#{name(member)} is not running"}
      pid -> {:ok, pid}
    end
  end

  defp name(%{parent_id: nil}), do: "root"
  defp name(member), do: member.handle

  # The parent's next wait or notice gets the child's next result.
  defp follow_up(state, child),
    do: update_member(state, child.session_id, &%{&1 | awaiting?: true, delivered?: false})

  defp count_send(state, id),
    do: update_member(state, id, &%{&1 | sent_this_turn: &1.sent_this_turn + 1})

  defp post(state, _from_id, text, :operator) do
    deliver_post(state, Map.keys(state.members), %{
      from: "operator",
      text: text,
      hop: 0,
      wake: false
    })

    {:reply, :ok, state}
  end

  defp post(state, from_id, text, nil) do
    sender = Map.fetch!(state.members, from_id)

    case guard(state, sender) do
      {:ok, hop} ->
        message = %{from: name(sender), text: text, hop: hop, wake: false}
        deliver_post(state, Map.keys(state.members) -- [from_id], message)
        {:reply, :ok, count_send(state, from_id)}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  defp deliver_post(state, ids, message) do
    for id <- ids,
        {:ok, pid} <- [running(state.members[id])],
        do: send(pid, {:agent, :message, message})
  end

  # Queued tasks that died before their DOWN arrived are skipped.
  defp grant_slots(state) do
    with true <- map_size(state.slots) < state.limits.generating,
         {{:value, {{pid, _tag} = from, ref, _id}}, queue} <- :queue.out(state.slot_queue) do
      state = %{state | slot_queue: queue}

      if Process.alive?(pid) do
        GenServer.reply(from, :ok)
        grant_slots(put_in(state.slots[pid], ref))
      else
        Process.demonitor(ref, [:flush])
        grant_slots(state)
      end
    else
      _full_or_empty -> state
    end
  end

  defp label(_state, %{status: :stopped}), do: :stopped

  defp label(state, %{session_id: id, status: status}) do
    cond do
      Enum.any?(:queue.to_list(state.slot_queue), &(elem(&1, 2) == id)) -> :waiting_slot
      id in Map.values(state.asking) -> :asking
      true -> status
    end
  end

  # Sent only when the lines change, and always once after a (re)start, so a
  # stale widget is cleared; kept unsent while the root is down.
  defp push_widget(state) do
    live = for id <- state.order, m = state.members[id], m.status != :stopped, do: m
    lines = widget_lines(state, live)

    with false <- lines == state.widget,
         pid when is_pid(pid) <- Registry.whereis({:server, state.root_id}) do
      send(pid, {:team, :widget, lines})
      %{state | widget: lines}
    else
      _unchanged_or_no_root -> state
    end
  end

  defp widget_lines(_state, []), do: nil

  defp widget_lines(state, members) do
    for m <- members,
        do: %{
          handle: m.handle,
          color: m.color,
          text: "#{label(state, m)} #{money(state.usage[m.session_id].cost)}"
        }
  end

  defp money(nil), do: "$-"
  defp money(cost) when cost < 1, do: "$" <> :erlang.float_to_binary(cost, decimals: 4)
  defp money(cost), do: "$" <> :erlang.float_to_binary(cost, decimals: 2)

  # A child that died or refused its task is stopped and not tracked.
  defp start_member(state, params, depth, task) do
    with {:ok, child_id} <- Yach.Sessions.start_agent(params),
         {:ok, state} <- start_task(state, child_id, params, depth, task) do
      {:reply, {:ok, params.handle}, push_widget(state)}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  defp start_task(state, child_id, params, depth, task) do
    :ok = Session.subscribe(child_id)

    with sup when is_pid(sup) <- Registry.whereis({:supervisor, child_id}),
         :ok <- Session.prompt(child_id, task) do
      row = %{
        id: child_id,
        handle: params.handle,
        agent: params.agent.name,
        agent_config: %{"color" => params.agent.color},
        parent_session_id: params.parent.id
      }

      member = %{member(row, depth, Process.monitor(sup), :idle) | awaiting?: true}
      {:ok, add(state, member)}
    else
      nil -> abandon(child_id, {:error, %SessionNotFound{session_id: child_id}})
      {:error, _} = error -> abandon(child_id, error)
    end
  end

  defp abandon(child_id, error) do
    Session.unsubscribe(child_id)
    Yach.Sessions.stop(child_id)
    error
  end

  defp fetch_agent(cwd, name) do
    case Yach.Agents.fetch(cwd, name) do
      {:ok, agent} -> {:ok, agent}
      :error -> {:error, %AgentNotFound{name: name}}
    end
  end

  defp isolation(%{isolation: :none}), do: :ok

  defp isolation(%{isolation: :workspace}),
    do: {:error, %AgentLimit{reason: :isolation_unavailable}}

  defp allowed(%{parent_session_id: nil}, _name), do: :ok

  defp allowed(%{agent_config: %{"allowed_subagents" => names}}, name) do
    if name in names, do: :ok, else: {:error, %AgentLimit{reason: :not_allowed}}
  end

  defp below(value, limit, _reason) when value <= limit, do: :ok
  defp below(_value, _limit, reason), do: {:error, %AgentLimit{reason: reason}}

  defp live_count(state) do
    Enum.count(state.members, fn {id, m} -> id != state.root_id and m.status != :stopped end)
  end

  defp descendant_handle?(state, handle, ancestor_id) do
    case state.handles do
      %{^handle => id} -> descendant?(state, id, ancestor_id)
      _ -> false
    end
  end

  defp descendant?(state, id, ancestor_id) do
    case state.members[id] do
      %{parent_id: nil} -> false
      %{parent_id: ^ancestor_id} -> true
      %{parent_id: parent_id} -> descendant?(state, parent_id, ancestor_id)
    end
  end

  defp running_descendants(state, id) do
    state.members
    |> Map.values()
    |> Enum.filter(&(&1.status != :stopped and descendant?(state, &1.session_id, id)))
    |> Enum.sort_by(&(-&1.depth))
    |> Enum.map(& &1.session_id)
  end

  defp busy?(state, id), do: state.members[id].awaiting? or not idle?(id)

  # A member's server can die between the lookup and the call.
  defp idle?(id) do
    Session.status(id) == :idle
  catch
    :exit, _dead -> false
  end

  # `ids` are stopped in order. A member with a task in flight reports it
  # cancelled, but not to a parent that is part of the same stop.
  defp stop_members(state, ids) do
    doomed = MapSet.new(ids)

    Enum.reduce(ids, state, fn id, state ->
      Yach.Sessions.stop(id)
      member = state.members[id]
      if member.sup_ref, do: Process.demonitor(member.sup_ref, [:flush])
      state = put_in(state.members[id], %{member | status: :stopped, sup_ref: nil})
      state = %{state | quiet: MapSet.delete(state.quiet, id)}

      if member.awaiting? do
        result = %{
          handle: member.handle,
          status: :cancelled,
          text: "stopped before finishing its task",
          change: nil
        }

        report(state, id, result, not MapSet.member?(doomed, member.parent_id))
      else
        state
      end
    end)
  end

  defp report(state, id, result, notify?) do
    member = %{state.members[id] | awaiting?: false, last_result: result}
    state = put_in(state.members[id], member)
    {taken?, state} = feed_waiters(state, member.handle, result)
    put_in(state.members[id].delivered?, taken? or (notify? and notify_parent(member, result)))
  end

  defp notify_parent(member, result) do
    case Registry.whereis({:server, member.parent_id}) do
      nil ->
        Logger.warning("dropping the result of #{member.handle}: its parent is not running")
        false

      pid ->
        send(pid, {:agent, :result, result})
        true
    end
  end

  defp feed_waiters(state, handle, result) do
    Enum.reduce(state.waiters, {false, state}, fn {ref, waiter}, {taken?, state} ->
      {pid, _tag} = waiter.from

      cond do
        handle not in waiter.pending ->
          {taken?, state}

        not Process.alive?(pid) ->
          Process.cancel_timer(waiter.timer)
          {taken?, %{state | waiters: Map.delete(state.waiters, ref)}}

        true ->
          waiter = %{
            waiter
            | pending: List.delete(waiter.pending, handle),
              results: Map.put(waiter.results, handle, result)
          }

          {true, finish_waiter(state, ref, waiter)}
      end
    end)
  end

  defp finish_waiter(state, ref, %{pending: []} = waiter) do
    Process.cancel_timer(waiter.timer)
    GenServer.reply(waiter.from, {:ok, Enum.map(waiter.handles, &waiter.results[&1])})
    %{state | waiters: Map.delete(state.waiters, ref)}
  end

  defp finish_waiter(state, ref, waiter), do: put_in(state.waiters[ref], waiter)

  # A result that never reached a waiter or the parent (quiet, parent down)
  # is returned as is. One lost to a team restart is rebuilt from the
  # member's head and counted as delivered.
  defp delivered(%{last_result: result, delivered?: false}) when result != nil, do: result

  defp delivered(member) do
    result = member.last_result || rebuilt(member)
    %{result | text: "[already delivered]\n" <> result.text}
  end

  defp rebuilt(member) do
    {:ok, session} = Store.fetch_session(member.session_id)
    status = if member.status == :stopped, do: :cancelled, else: :done
    text = session.head_message_id |> final_text(status) |> Output.tail()
    %{handle: member.handle, status: status, text: text, change: nil}
  end

  defp final_text(id, outcome) do
    case message_text(id) do
      "" -> "(no final message; turn ended: #{outcome})"
      text -> text
    end
  end

  defp message_text(nil), do: ""

  defp message_text(id) do
    case Store.fetch_message(id) do
      {:ok, %{message: %{role: :assistant, content: text}}} when is_binary(text) ->
        text

      {:ok, %{message: %{role: :assistant, content: parts}}} when is_list(parts) ->
        for %Sycophant.Message.Content.Text{text: text} <- parts, into: "", do: text

      {:ok, _not_assistant} ->
        ""
    end
  end
end
