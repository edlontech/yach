defmodule Yach.Tools.Bash do
  @moduledoc """
  Executes a shell command inside the session working directory.

  Output is capped by `Output.tail/2`; a cut output is saved in full under
  `~/.yach/tmp/output` and the result names the file. `timeout_s` kills a foreground command
  after that many seconds, and the session's tool deadline grows by the
  same amount (see `Yach.Session.Server`). Standard input is closed, so
  a command that reads stdin (`cat`, `wc`, `rg` without a path) sees EOF
  instead of blocking on the port forever. A foreground command traps exits
  while it runs, so a timeout or cancel that stops the calling task also
  kills the command's process tree.
  """
  @behaviour Yach.Tool
  alias Yach.Session.Jobs
  alias Yach.Tool.Output

  @impl true
  def spec do
    {max_lines, _bytes} = Output.limits()

    %Sycophant.Tool{
      name: "bash",
      description:
        "Run a shell command in the session working directory. Output keeps only the last #{max_lines} lines / #{Output.size()}, " <>
          "so pipe through head, tail or grep when you only need part of it. " <>
          "When output is cut, the full output is saved to a file named in the result. " <>
          "Set timeout_s to kill the command after that many seconds (default: the tools.timeout setting). " <>
          "Set background: true to start a background job and keep working.",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "command" => %{"type" => "string"},
          "timeout_s" => %{
            "type" => "integer",
            "description" => "seconds before the command is killed"
          },
          "background" => %{"type" => "boolean"}
        },
        "required" => ["command"]
      },
      function: nil,
      strict: false
    }
  end

  @impl true
  def call(%{"command" => command, "background" => true}, context) when is_binary(command) do
    {:ok, id} = Jobs.start_shell(context, command)
    {:ok, %{summary: summary}} = Jobs.output(context.session_id, id)

    {:ok,
     "job #{id} started (bash): #{summary}. Use the jobs tool to check it; you will be notified when it finishes."}
  end

  def call(%{"command" => command} = args, %{cwd: cwd}) when is_binary(command) do
    case limit(args["timeout_s"]) do
      {:ok, limit} -> run(command, cwd, limit)
      :error -> {:error, "timeout_s must be a positive whole number of seconds; nothing was run"}
    end
  end

  def call(_, _), do: {:error, "missing command"}

  defp limit(nil), do: {:ok, nil}

  defp limit(seconds) when is_integer(seconds) and seconds > 0,
    do: {:ok, {System.monotonic_time(:millisecond) + seconds * 1_000, seconds}}

  defp limit(_seconds), do: :error

  defp run(command, cwd, limit) do
    trap? = Process.flag(:trap_exit, true)
    {port, os_pid} = Jobs.open_shell(command, cwd)
    Process.unlink(port)

    try do
      collect(port, os_pid, [], limit)
    after
      Process.flag(:trap_exit, trap?)
    end
  end

  # `limit` is nil, `{deadline_ms, seconds}`, or `{:killed, seconds}` once the
  # deadline passed and the tree was signalled; the exit status still ends it.
  defp collect(port, os_pid, acc, limit) do
    receive do
      {^port, {:data, chunk}} ->
        collect(port, os_pid, [acc | chunk], limit)

      {^port, {:exit_status, code}} ->
        output = acc |> IO.iodata_to_binary() |> Output.tail(save: true)
        {:ok, output <> status(code, limit)}

      {:EXIT, _from, :normal} ->
        collect(port, os_pid, acc, limit)

      # Killed off this process, so whoever stops the task is not held up by
      # the tree walk; the shell outlives the closed port until it is signalled.
      {:EXIT, _from, reason} ->
        spawn(fn -> Jobs.kill_tree(os_pid) end)
        exit(reason)
    after
      remaining(limit) ->
        {_deadline, seconds} = limit
        Jobs.kill_tree(os_pid)
        collect(port, os_pid, acc, {:killed, seconds})
    end
  end

  defp remaining({deadline, _seconds}) when is_integer(deadline),
    do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp remaining(_limit), do: :infinity

  defp status(_code, {:killed, seconds}), do: "\n[killed after #{seconds}s timeout]"
  defp status(0, _limit), do: ""
  defp status(code, _limit), do: "\n[exit #{code}]"
end
