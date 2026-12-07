defmodule Yach.Tools.A2A do
  @moduledoc """
  The `a2a` tool: lists the remote A2A agents a session can use, shows their
  cards, sends them messages and follows, fetches or cancels their tasks.

  `Yach.A2A.Directory` registers it per scope with at least one agent; it is
  never a startup built-in. A `send` waits until the task finishes or needs
  input, or until two seconds before the call's deadline, and then answers
  with the task as it is, its id included, so the model can `get` it later; it
  never cancels the remote task; on a short budget the margin shrinks to a
  quarter of it. Agents with streaming are followed through
  `SendStreamingMessage`; others are sent the message with
  `returnImmediately` and polled with `GetTask` (1 s, doubling to 10 s), as
  `get` with `wait: true` does.
  """
  @behaviour Yach.Tool

  alias Yach.A2A.Client
  alias Yach.A2A.Directory
  alias Yach.A2A.Render
  alias Yach.Session.Jobs

  @actions ["list", "card", "send", "get", "cancel"]
  @margin 2_000
  @retries 5
  @request_budget 60_000
  @background_stream :timer.hours(24)
  @holder_grace 30_000

  @impl true
  def spec do
    %Sycophant.Tool{
      name: "a2a",
      description:
        "Delegate work to remote A2A agents. " <>
          "list: the configured agents. card: an agent's description and skills. " <>
          "send: a message to an agent; waits until the task finishes or needs input, " <>
          "then returns its result with task_id and context_id. To answer an agent that " <>
          "needs input, send again with the same task_id and context_id. A task still " <>
          "running when the call ends keeps running: call get with its task_id later " <>
          "(wait: true waits for it). cancel: stop a task.",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "action" => %{"type" => "string", "enum" => @actions},
          "agent" => %{"type" => "string", "description" => "Agent id from list"},
          "message" => %{"type" => "string"},
          "task_id" => %{"type" => "string"},
          "context_id" => %{"type" => "string"},
          "background" => %{
            "type" => "boolean",
            "description" => "send: run as a background job"
          },
          "wait" => %{"type" => "boolean", "description" => "get: wait until the task ends"}
        },
        "required" => ["action"]
      },
      function: nil,
      strict: false
    }
  end

  @impl true
  def call(%{"action" => "list"}, context), do: list(context)

  def call(%{"action" => action} = args, context) when action in @actions do
    keys = Yach.ProjectTrust.scope_keys(context.cwd)
    deadline = deadline(context)

    with {:ok, id} <- string(args, "agent"),
         {:ok, declaration, card} <- Directory.fetch(keys, id, deadline_ms: deadline) do
      if action == "card",
        do: {:ok, Render.card(card)},
        else:
          run(action, args, %{
            id: id,
            declaration: declaration,
            card: card,
            deadline: deadline,
            context: context
          })
    end
    |> error_text(args["agent"])
  end

  def call(%{"action" => action}, _context) when is_binary(action),
    do: {:error, "unknown action #{action}"}

  def call(_args, _context), do: {:error, "missing action"}

  defp list(context) do
    case context.cwd
         |> Yach.ProjectTrust.scope_keys()
         |> Directory.load_cards(deadline(context)) do
      [] -> {:ok, "no A2A agents configured"}
      agents -> {:ok, Enum.map_join(agents, "\n", &Directory.line/1)}
    end
  end

  defp run(action, args, agent) do
    deadline = min(agent.deadline, now() + agent.declaration.call_timeout)

    with {:ok, target} <- Client.target(agent.declaration, agent.card),
         do: action(action, args, %{agent | deadline: deadline} |> Map.put(:target, target))
  end

  defp action("send", args, agent) do
    with {:ok, text} <- string(args, "message") do
      message =
        %{
          "role" => "ROLE_USER",
          "messageId" => Ecto.UUID.generate(),
          "parts" => [%{"text" => text}]
        }
        |> put_optional("taskId", args["task_id"])
        |> put_optional("contextId", args["context_id"])

      if args["background"] == true,
        do: background(message, text, agent),
        else: deliver(message, agent)
    end
  end

  defp action("get", args, agent) do
    with {:ok, task_id} <- string(args, "task_id"),
         {:ok, task} <- Client.get_task(agent.target, task_id, deadline_ms: agent.deadline) do
      if args["wait"] == true, do: poll(task, agent), else: {:ok, Render.task(task)}
    end
  end

  defp action("cancel", args, agent) do
    with {:ok, task_id} <- string(args, "task_id"),
         {:ok, task} <- Client.cancel_task(agent.target, task_id, deadline_ms: agent.deadline),
         do: {:ok, Render.task(task)}
  end

  defp deliver(message, agent) do
    if get_in(agent.card, ["capabilities", "streaming"]) == true,
      do: stream(message, agent),
      else: send_and_poll(message, agent)
  end

  # A background send is a job (`Yach.Session.Jobs.start_task/5`) that runs
  # the same send, emitting each task state and update into the job's output.
  # The job's timeout is the only end: the send follows the task until it
  # settles, polling after a stream that ends early (or after
  # @background_stream) and retrying a few failed checks; each request has
  # @request_budget. Killing or timing out the job cancels the remote task once
  # its id is known, which for a continued task is from the start.
  defp background(message, text, agent) do
    holder = holder(agent.context.server, message["taskId"])
    summary = String.slice("#{agent.id}: #{text |> String.split("\n") |> hd()}", 0, 80)
    target = agent.target

    run = fn emit ->
      send(holder, {:watch, self()})
      job = Map.merge(agent, %{deadline: now() + @background_stream, emit: emit, holder: holder})
      error_text(deliver(message, job), agent.id)
    end

    on_stop = fn ->
      with id when is_binary(id) <- take(holder),
           do: Client.cancel_task(target, id, deadline_ms: now() + 10_000)
    end

    {:ok, id} = Jobs.start_task(agent.context, :a2a, summary, run, on_stop)

    {:ok,
     "job #{id} started (a2a): #{summary}. Use the jobs tool to check it; " <>
       "you will be notified when it finishes."}
  end

  defp stream(message, agent) do
    case Client.stream_message(agent.target, message, observer(agent),
           deadline_ms: agent.deadline
         ) do
      {:ok, {:message, reply}, _ended_early?} ->
        {:ok, Render.message(reply)}

      {:ok, {:task, task}, false} ->
        {:ok, Render.task(task)}

      {:ok, {:task, task}, true} when is_map_key(agent, :emit) ->
        observed(agent, task)
        poll(task, agent)

      {:ok, {:task, task}, true} ->
        note =
          if now() >= agent.deadline,
            do: still_working(task),
            else: "[stream ended early; call get with task_id #{task["id"]}]"

        {:ok, Render.task(task, note: note)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp send_and_poll(message, agent) do
    deadline =
      if is_map_key(agent, :emit), do: now() + @request_budget, else: agent.deadline

    case Client.send_message(agent.target, message,
           deadline_ms: deadline,
           return_immediately: true
         ) do
      {:ok, {:message, reply}} ->
        {:ok, Render.message(reply)}

      {:ok, {:task, task}} ->
        observed(agent, task)
        poll(task, agent)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Polls GetTask with backoff until the task settles or the deadline. A check
  # that fails or times out still answers with the last known task, so its id
  # is never lost.
  defp poll(task, agent, delay \\ 1_000) do
    cond do
      settled?(task) ->
        {:ok, Render.task(task)}

      not is_map_key(agent, :emit) and now() + delay >= agent.deadline ->
        {:ok, Render.task(task, note: still_working(task))}

      true ->
        Process.sleep(delay)
        check(task, agent, delay)
    end
  end

  defp check(task, agent, delay) do
    deadline =
      if is_map_key(agent, :emit), do: now() + @request_budget, else: agent.deadline

    case Client.get_task(agent.target, task["id"], deadline_ms: deadline) do
      {:ok, polled} ->
        if Render.state(polled) != Render.state(task), do: observed(agent, polled)
        poll(polled, Map.delete(agent, :failures), min(delay * 2, 10_000))

      {:error, reason} when is_map_key(agent, :emit) and is_binary(reason) ->
        retry(task, agent, delay, reason)

      {:error, reason} when is_map_key(agent, :emit) ->
        {:error, reason}

      {:error, reason} ->
        {:ok, Render.task(task, note: unchecked(task, reason, agent.id))}
    end
  end

  # A background send retries a failed check a few times before failing.
  defp retry(task, agent, delay, reason) do
    failures = Map.get(agent, :failures, 0) + 1

    if failures >= @retries,
      do: {:error, "could not check task #{task["id"]}: #{reason}"},
      else: poll(task, Map.put(agent, :failures, failures), min(delay * 2, 10_000))
  end

  # In a background send, each task state and update goes to the job output
  # and the task id to the holder `on_stop` reads; otherwise nothing.
  defp observer(%{emit: _} = agent) do
    fn
      %{"task" => task} -> observed(agent, task)
      event -> observed_update(agent, event)
    end
  end

  defp observer(_agent), do: fn _event -> :ok end

  defp observed(%{emit: emit, holder: holder}, %{"id" => id} = task) do
    send(holder, {:put, id})
    emit.("task #{id} #{Render.state(task)}\n")
  end

  defp observed(_agent, _task), do: :ok

  defp observed_update(%{emit: emit, holder: holder}, event) do
    with %{"taskId" => id} <- event["statusUpdate"] || event["artifactUpdate"],
         do: send(holder, {:put, id})

    if line = Render.event(event), do: emit.(line <> "\n")
  end

  # Holds the task id of a background send for its `on_stop`. It ends when
  # read, with the session, or @holder_grace after the job's run has ended
  # (`on_stop` runs right after a kill or timeout ends the run).
  defp holder(server, id) do
    spawn(fn ->
      Process.monitor(server)
      hold(id, :infinity)
    end)
  end

  defp hold(id, wait) do
    receive do
      {:put, id} ->
        hold(id, wait)

      {:watch, run} ->
        Process.monitor(run)
        hold(id, wait)

      {:take, from} ->
        send(from, {:task_id, id})

      {:DOWN, _monitor, :process, _pid, _reason} when wait == :infinity ->
        hold(id, @holder_grace)
    after
      wait -> :ok
    end
  end

  defp take(holder) do
    send(holder, {:take, self()})

    receive do
      {:task_id, id} -> id
    after
      1_000 -> nil
    end
  end

  defp unchecked(task, reason, id) do
    reason = if is_binary(reason), do: reason, else: "sign-in required, run /a2a login #{id}"
    "[could not check the task (#{reason}); call get with task_id #{task["id"]}]"
  end

  defp settled?(task), do: Render.final?(task) or Render.interrupted?(task)

  defp still_working(task), do: "[still working; call get with task_id #{task["id"]}]"

  defp string(args, key) do
    case args[key] do
      value when is_binary(value) and value != "" -> {:ok, value}
      _missing -> {:error, "missing #{key}"}
    end
  end

  defp put_optional(map, _key, nil), do: map
  defp put_optional(map, key, value), do: Map.put(map, key, value)

  defp error_text({:error, :needs_auth}, id),
    do: {:error, "sign-in required, run /a2a login #{id}"}

  defp error_text(result, _id), do: result

  # Answers a little before the call's deadline, but never spends more than a
  # quarter of a short budget on that margin.
  defp deadline(context) do
    now = now()
    deadline = Map.get(context, :deadline_ms, now + 120_000)
    deadline - min(@margin, div(max(deadline - now, 0), 4))
  end

  defp now, do: System.monotonic_time(:millisecond)
end
