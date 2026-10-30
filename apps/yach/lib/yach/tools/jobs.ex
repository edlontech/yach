defmodule Yach.Tools.Jobs do
  @moduledoc "Inspects and controls the session's background jobs."
  @behaviour Yach.Tool

  alias Yach.Session.Jobs
  alias Yach.Tool.Output

  @impl true
  def spec do
    %Sycophant.Tool{
      name: "jobs",
      description:
        "Inspect background jobs started with background: true. " <>
          "List, read output, wait for or kill a job. " <>
          "wait blocks until the job ends or the call's deadline.",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "action" => %{"type" => "string", "enum" => ["list", "output", "wait", "kill"]},
          "id" => %{"type" => "string"}
        },
        "required" => ["action"]
      },
      function: nil,
      strict: false
    }
  end

  @impl true
  def call(%{"action" => "list"}, context) do
    case Jobs.list(context.session_id) do
      [] -> {:ok, "no jobs"}
      jobs -> {:ok, Enum.map_join(jobs, "\n", &summary/1)}
    end
  end

  def call(%{"action" => action, "id" => id}, context)
      when action in ["output", "wait"] and is_binary(id) do
    result =
      if action == "wait" do
        now = System.monotonic_time(:millisecond)
        timeout = max(Map.get(context, :deadline_ms, now + 120_000) - now - 2_000, 1_000)
        Jobs.wait(context.session_id, id, timeout)
      else
        Jobs.output(context.session_id, id)
      end

    case result do
      {:ok, job} ->
        if action == "wait" and job.status != :running,
          do: send(context.server, {:job, :closed, id, context.tool_call_id})

        {:ok, render(job, action)}

      {:error, :unknown} ->
        {:error, "unknown job #{id}"}
    end
  end

  def call(%{"action" => "kill", "id" => id}, context) when is_binary(id) do
    case Jobs.kill(context.session_id, id) do
      :ok ->
        send(context.server, {:job, :closed, id, context.tool_call_id})
        {:ok, "job #{id} killed"}

      {:error, :finished} ->
        {:error, "job #{id} already finished"}

      {:error, :unknown} ->
        {:error, "unknown job #{id}"}
    end
  end

  def call(%{"action" => action}, _context) when action in ["output", "wait", "kill"],
    do: {:error, "missing id"}

  def call(_arguments, _context), do: {:error, "unknown action"}

  @doc "Formats a job status for tool output and session notifications."
  @spec status_text(Jobs.status()) :: String.t()
  def status_text({:exit, code}), do: "exit #{code}"

  def status_text(status) when status in [:running, :error, :killed, :timeout],
    do: Atom.to_string(status)

  defp summary(job) do
    status =
      if job.status == :running,
        do: "running #{age(job)}s",
        else: "#{status_text(job.status)}, #{age(job)}s ago"

    "job #{job.id} (#{job.kind}) #{status}: #{job.summary}"
  end

  defp render(job, action) do
    header =
      case {job.status, action} do
        {:running, "wait"} ->
          "[job #{job.id} still running after #{age(job)}s, call wait again or continue]"

        {:running, _} ->
          "[job #{job.id} running #{age(job)}s]"

        {status, _} ->
          "[job #{job.id} finished: #{status_text(status)}]"
      end

    body = Output.tail(job.output)
    body = if job.truncated?, do: "[output truncated]\n" <> body, else: body
    header <> "\n" <> body
  end

  defp age(job), do: div(System.monotonic_time(:millisecond) - job.started_at, 1_000)
end
