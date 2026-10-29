defmodule Yach.Tools.Agents do
  @moduledoc """
  Spawns agents and inspects, waits for or stops the caller's descendants.
  A `wait` cut short by a team crash returns an error asking to wait again.
  """
  @behaviour Yach.Tool

  alias Yach.Team

  @impl true
  def spec do
    %Sycophant.Tool{
      name: "agents",
      description:
        "Spawn an agent for a task, list descendants, wait for results or stop an agent.",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "action" => %{"type" => "string", "enum" => ["spawn", "list", "wait", "stop"]},
          "agent" => %{"type" => "string"},
          "task" => %{"type" => "string"},
          "context" => %{"type" => "string", "enum" => ["fresh", "fork"]},
          "handles" => %{"type" => "array", "items" => %{"type" => "string"}},
          "handle" => %{"type" => "string"}
        },
        "required" => ["action"]
      },
      function: nil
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
      [] -> {:ok, "no agents"}
      agents -> {:ok, Enum.map_join(agents, "\n", &"#{&1.handle} (#{&1.agent}) #{&1.status}")}
    end
  end

  def call(%{"action" => "wait", "handles" => [_ | _] = handles}, context) do
    if Enum.all?(handles, &is_binary/1) do
      now = System.monotonic_time(:millisecond)
      timeout = max(Map.get(context, :deadline_ms, now + 120_000) - now - 2_000, 1_000)

      case wait(context.session_id, handles, timeout) do
        {:ok, results} ->
          for %{handle: handle} <- results,
              do: send(context.server, {:agent, :closed, handle, context.tool_call_id})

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

  def call(%{"action" => "wait"}, _context),
    do: {:error, "handles must be a non-empty list of strings"}

  def call(%{"action" => "stop"}, _context), do: {:error, "missing handle"}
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

  defp error_text(reason) when is_exception(reason), do: Exception.message(reason)
  defp error_text(reason) when is_binary(reason), do: reason
  defp error_text(reason), do: inspect(reason)

  defp render({:running, handle}), do: "[#{handle} still running, call wait again or continue]"
  defp render(result), do: "[#{result.handle} #{result.status}]\n#{result.text}"
end
