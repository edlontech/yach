defmodule Yach.Tools.Agents do
  @moduledoc """
  Spawns agents, lists the team and sends direct messages or channel posts.
  Waits for, stops or reads the persisted chat log (`log`) of only the
  caller's descendants, running or finished; `last` keeps only the log's
  last messages.
  `wait` returns as soon as one of its handles has a result.
  Tool results in a log are cut to 2000 characters and the whole log is
  capped with `Output.tail/1`.
  A `wait` cut short by a team crash returns an error asking to wait again.
  """
  @behaviour Yach.Tool

  alias Yach.Session.History
  alias Yach.Team
  alias Yach.Tool.Output

  @result_limit 2_000

  @impl true
  def spec do
    %Sycophant.Tool{
      name: "agents",
      description:
        "Spawn an agent, list the team, send direct messages or post to the team channel, " <>
          "wait for results (returns when the first listed agent finishes; the rest report later), " <>
          "stop descendants, or read a descendant's chat log " <>
          "(log with handle, optional last for only the last messages; works while it runs).",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "action" => %{
            "type" => "string",
            "enum" => ["spawn", "list", "wait", "stop", "send", "post", "log"]
          },
          "agent" => %{"type" => "string"},
          "task" => %{"type" => "string"},
          "context" => %{"type" => "string", "enum" => ["fresh", "fork"]},
          "handles" => %{"type" => "array", "items" => %{"type" => "string"}},
          "handle" => %{"type" => "string"},
          "last" => %{
            "type" => "integer",
            "minimum" => 1,
            "description" => "log: last N messages"
          },
          "to" => %{"type" => "string", "description" => "A handle, parent or root"},
          "text" => %{"type" => "string"}
        },
        "required" => ["action"]
      },
      function: nil,
      strict: false
    }
  end

  @impl true
  def call(%{"action" => "spawn"} = args, context) do
    with {:ok, handle} <- spawn_agent(args, context) do
      send(context.server, {:agent, :spawned, handle, context.tool_call_id})
      {:ok, "spawned #{handle}"}
    end
  end

  def call(%{"action" => "list"}, context) do
    case Team.roster(context.session_id) do
      [] ->
        {:ok, "no agents"}

      agents ->
        descriptions = Map.new(Yach.Agents.list(context.cwd), &{&1.name, &1.description})

        lines = Enum.map(agents, &render_member(&1, descriptions))

        {:ok, Enum.join(["root (operator session)" | lines], "\n")}
    end
  end

  def call(%{"action" => "send", "to" => to, "text" => text}, context)
      when is_binary(to) and is_binary(text) do
    target = if to == "parent", do: :parent, else: to

    with :ok <- Team.send(context.session_id, target, text), do: {:ok, "sent to #{to}"}
  end

  def call(%{"action" => "send"}, _context), do: {:error, "missing to or text"}

  def call(%{"action" => "post", "text" => text}, context) when is_binary(text) do
    with :ok <- Team.post(context.session_id, text), do: {:ok, "posted to the team"}
  end

  def call(%{"action" => "post"}, _context), do: {:error, "missing text"}

  def call(%{"action" => "wait", "handles" => [_ | _] = handles}, context) do
    if Enum.all?(handles, &is_binary/1) do
      now = System.monotonic_time(:millisecond)
      timeout = max(Map.get(context, :deadline_ms, now + 120_000) - now - 2_000, 1_000)

      case wait(context.session_id, handles, timeout) do
        {:ok, results} ->
          notify_closed(results, context)
          {:ok, Enum.map_join(results, "\n\n", &render/1)}

        {:error, text} ->
          {:error, text}
      end
    else
      {:error, "handles must be a non-empty list of strings"}
    end
  end

  def call(%{"action" => "stop", "handle" => handle}, context) when is_binary(handle) do
    case Team.stop(context.session_id, handle) do
      :ok -> {:ok, "stopped #{handle}"}
      {:error, :unknown} -> {:error, "unknown agent #{handle}"}
    end
  end

  def call(%{"action" => "log", "handle" => handle} = args, context) when is_binary(handle) do
    with {:ok, last} <- last(args),
         {:ok, id} <- Team.member_session(context.session_id, handle) do
      {:ok, session} = Yach.Store.fetch_session(id)

      rows = History.load(session.head_message_id)
      rows = if last, do: Enum.take(rows, -last), else: rows

      case rows do
        [] ->
          {:ok, "#{handle} has no messages"}

        rows ->
          {:ok, rows |> Enum.map_join("\n\n", &entry(&1.message)) |> Output.tail()}
      end
    end
  end

  def call(%{"action" => "wait"}, _context),
    do: {:error, "handles must be a non-empty list of strings"}

  def call(%{"action" => action}, _context) when action in ["stop", "log"],
    do: {:error, "missing handle"}

  def call(_arguments, _context), do: {:error, "unknown action"}

  @doc """
  Spawns `args["agent"]` with `args["task"]` and optional `args["context"]`
  for `context.session_id`. Unlike a `spawn` call it stamps no tool result,
  so `/agent` uses it directly.
  """
  @spec spawn_agent(map(), %{session_id: String.t()}) ::
          {:ok, Team.handle()} | {:error, String.t()}
  def spawn_agent(%{"agent" => agent, "task" => task} = args, context)
      when is_binary(agent) and is_binary(task) do
    with true <- String.trim(agent) != "" and String.trim(task) != "",
         {:ok, mode} <- context_mode(Map.get(args, "context", "fresh")),
         {:ok, handle} <- Team.spawn(context.session_id, agent, task, context: mode) do
      {:ok, handle}
    else
      false -> {:error, "missing agent or task"}
      {:error, reason} -> {:error, error_text(reason)}
    end
  end

  def spawn_agent(_args, _context), do: {:error, "missing agent or task"}

  defp wait(session_id, handles, timeout) do
    Team.wait(session_id, handles, timeout)
  catch
    :exit, _team_down -> {:error, "wait interrupted, call wait again"}
  end

  defp context_mode("fresh"), do: {:ok, :fresh}
  defp context_mode("fork"), do: {:ok, :fork}
  defp context_mode(_other), do: {:error, "context must be fresh or fork"}

  defp last(%{"last" => n}) when is_integer(n) and n > 0, do: {:ok, n}
  defp last(%{"last" => _other}), do: {:error, "last must be a positive integer"}
  defp last(_args), do: {:ok, nil}

  defp error_text(reason) when is_exception(reason), do: Exception.message(reason)
  defp error_text(reason) when is_binary(reason), do: reason
  defp error_text(reason), do: inspect(reason)

  defp render_member(member, descriptions) do
    description =
      case Map.fetch(descriptions, member.agent) do
        {:ok, text} -> ": #{text}"
        :error -> ""
      end

    "#{member.handle} (#{member.agent}) #{member.status}, parent #{member.parent}#{description}"
  end

  defp entry(%{role: :tool_result} = message) do
    text = text(message.content)

    text =
      if String.length(text) > @result_limit,
        do: String.slice(text, 0, @result_limit) <> "\n[truncated]",
        else: text

    "[tool_result #{message.tool_call_id}]\n#{text}"
  end

  defp entry(message) do
    calls =
      for call <- message.tool_calls || [],
          do: "\n[tool_call #{call.id}] #{call.name} #{JSON.encode!(call.arguments)}"

    "[#{message.role}]\n#{text(message.content)}#{calls}"
  end

  defp text(text) when is_binary(text), do: text

  defp text(parts) when is_list(parts),
    do:
      Enum.map_join(parts, fn
        %Sycophant.Message.Content.Text{text: text} -> text
        _other -> ""
      end)

  defp text(_none), do: ""

  defp render({:running, handle}), do: "[#{handle} still running, call wait again or continue]"
  defp render(result), do: "[#{result.handle} #{result.status}]\n#{result.text}"

  defp notify_closed(results, context) do
    for %{handle: handle} <- results,
        do: send(context.server, {:agent, :closed, handle, context.tool_call_id})
  end
end
