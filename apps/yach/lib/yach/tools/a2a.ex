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

  @actions ["list", "card", "send", "get", "cancel"]
  @margin 2_000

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

  def call(%{"action" => "send", "background" => true}, _context),
    do: {:error, "background sends are not supported yet"}

  def call(%{"action" => action} = args, context) when action in @actions do
    keys = Yach.ProjectTrust.scope_keys(context.cwd)
    deadline = deadline(context)

    with {:ok, id} <- string(args, "agent"),
         {:ok, declaration, card} <- Directory.fetch(keys, id, deadline_ms: deadline) do
      if action == "card",
        do: {:ok, Render.card(card)},
        else:
          run(action, args, %{id: id, declaration: declaration, card: card, deadline: deadline})
    end
    |> error_text()
  end

  def call(%{"action" => action}, _context) when is_binary(action),
    do: {:error, "unknown action #{action}"}

  def call(_args, _context), do: {:error, "missing action"}

  defp list(context) do
    keys = Yach.ProjectTrust.scope_keys(context.cwd)
    deadline = deadline(context)

    case Directory.agents(keys) do
      [] ->
        {:ok, "no A2A agents configured"}

      agents ->
        agents
        |> Enum.filter(&is_nil(&1.card))
        |> Task.async_stream(&Directory.fetch(keys, &1.id, deadline_ms: deadline),
          timeout: :infinity,
          ordered: false
        )
        |> Stream.run()

        {:ok, keys |> Directory.agents() |> Enum.map_join("\n", &line/1)}
    end
  end

  defp line(%{id: id, scope: scope, card: %{} = card}),
    do: "#{id} (#{scope}): #{card["name"]}, #{length(List.wrap(card["skills"]))} skills"

  defp line(%{id: id, scope: scope, error: error}),
    do: "#{id} (#{scope}): #{error || "card not loaded"}"

  defp run(action, args, agent) do
    with {:ok, target} <- Client.target(agent.declaration, agent.card),
         do: action(action, args, Map.put(agent, :target, target))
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

      if get_in(agent.card, ["capabilities", "streaming"]) == true,
        do: stream(message, agent),
        else: send_and_poll(message, agent)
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

  defp stream(message, agent) do
    case Client.stream_message(agent.target, message, fn _event -> :ok end,
           deadline_ms: agent.deadline
         ) do
      {:ok, {:message, reply}, _ended_early?} ->
        {:ok, Render.message(reply)}

      {:ok, {:task, task}, false} ->
        {:ok, Render.task(task)}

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
    case Client.send_message(agent.target, message,
           deadline_ms: agent.deadline,
           return_immediately: true
         ) do
      {:ok, {:message, reply}} -> {:ok, Render.message(reply)}
      {:ok, {:task, task}} -> poll(task, agent)
      {:error, reason} -> {:error, reason}
    end
  end

  # Polls GetTask with backoff until the task settles or the deadline. A check
  # that fails or times out still answers with the last known task, so its id
  # is never lost.
  defp poll(task, agent, delay \\ 1_000) do
    cond do
      settled?(task) ->
        {:ok, Render.task(task)}

      now() + delay >= agent.deadline ->
        {:ok, Render.task(task, note: still_working(task))}

      true ->
        Process.sleep(delay)

        case Client.get_task(agent.target, task["id"], deadline_ms: agent.deadline) do
          {:ok, task} -> poll(task, agent, min(delay * 2, 10_000))
          {:error, reason} -> {:ok, Render.task(task, note: unchecked(task, reason))}
        end
    end
  end

  defp unchecked(task, reason) do
    reason = if is_binary(reason), do: reason, else: "sign-in required"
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

  defp error_text({:error, :needs_auth}), do: {:error, "sign-in required"}
  defp error_text(result), do: result

  # Answers a little before the call's deadline, but never spends more than a
  # quarter of a short budget on that margin.
  defp deadline(context) do
    now = now()
    deadline = Map.get(context, :deadline_ms, now + 120_000)
    deadline - min(@margin, div(max(deadline - now, 0), 4))
  end

  defp now, do: System.monotonic_time(:millisecond)
end
