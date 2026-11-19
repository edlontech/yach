defmodule Yach.PortableHooks.Command do
  @moduledoc """
  Runs a `command` hook handler.

  The payload goes to the command's stdin, followed by EOF. Stdout and stderr
  are read separately: stdout through the port, capped at #{div(1_048_576, 1024)} KiB
  (more fails the hook), stderr through a file the shell caps at 64 KiB.
  `CLAUDE_PROJECT_DIR` is exported to shell hooks and substituted for
  `${CLAUDE_PROJECT_DIR}` in exec-form argv entries.

  With `"args"` the command is spawned directly (exec form), otherwise it
  runs through `bash -c`, or `pwsh` with
  `"shell": "powershell"`. The port owner monitors the hook task and
  stops the command tree and removes its scratch files if the task dies.
  """

  alias Yach.PortableHooks.Handler
  alias Yach.Session.Jobs

  @stdout_max 1_048_576
  @stderr_max 65_536

  # Runs "$@" with stdin from $1 and stderr through `head` into $2, stdout
  # left on the port, then exits with the command's status.
  @wrapper """
  in=$1 err=$2 max=$3
  shift 3
  exec 3>&1
  code=$( { { "$@" <"$in" 4>&-; echo $? >&4; } 2>&1 1>&3 3>&- | { head -c "$max" >"$err"; cat >/dev/null; } 3>&- 4>&-; } 4>&1 )
  exit "${code:-1}"
  """

  @doc "Runs the command with `payload` as JSON on stdin."
  @spec run(map(), map(), map()) :: Handler.result()
  def run(%{"command" => command} = handler, payload, %{cwd: cwd} = context)
      when is_binary(command) and is_binary(cwd) do
    root = context[:project_root] || cwd

    with {:ok, argv} <- argv(handler, root) do
      owner = self()

      {pid, monitor} =
        spawn_monitor(fn ->
          owner_ref = Process.monitor(owner)
          send(owner, {self(), execute(argv, payload, cwd, root, owner_ref)})
        end)

      receive do
        {^pid, result} ->
          Process.demonitor(monitor, [:flush])
          result

        {:DOWN, ^monitor, :process, ^pid, reason} ->
          {:error, {:command_exit, reason}}
      end
    end
  end

  def run(_handler, _payload, _context),
    do: {:error, {:invalid_handler, "command must be a string"}}

  defp argv(%{"command" => command, "args" => args}, cwd) when is_list(args) do
    if Enum.all?(args, &is_binary/1),
      do: {:ok, Enum.map([command | args], &placeholders(&1, cwd))},
      else: {:error, {:invalid_handler, "args must be a list of strings"}}
  end

  defp argv(%{"args" => _}, _cwd), do: {:error, {:invalid_handler, "args must be a list"}}

  defp argv(%{"command" => command} = handler, _root) do
    # Keep project paths in argv or the environment, never in shell source.
    case Map.get(handler, "shell") do
      nil -> {:ok, ["bash", "-c", command]}
      "bash" -> {:ok, ["bash", "-c", command]}
      "powershell" -> {:ok, ["pwsh", "-NoProfile", "-Command", command]}
      other -> {:error, {:invalid_handler, "unsupported shell #{inspect(other)}"}}
    end
  end

  defp placeholders(text, cwd), do: String.replace(text, "${CLAUDE_PROJECT_DIR}", cwd)

  defp execute(argv, payload, cwd, root, owner_ref) do
    dir = scratch!()

    try do
      input = Path.join(dir, "in")
      err = Path.join(dir, "err")
      File.write!(input, JSON.encode!(payload))
      File.write!(err, "")
      exec(argv, input, err, cwd, root, owner_ref) |> result(fn -> File.read!(err) end)
    after
      File.rm_rf(dir)
    end
  end

  defp exec(argv, input, err, cwd, root, owner_ref) do
    sh = System.find_executable("sh") || raise "sh not found on PATH"

    port =
      Port.open({:spawn_executable, sh}, [
        :binary,
        :exit_status,
        :use_stdio,
        :hide,
        cd: cwd,
        env: [{~c"CLAUDE_PROJECT_DIR", String.to_charlist(root)}],
        args: ["-c", @wrapper, "yach-hook", input, err, Integer.to_string(@stderr_max) | argv]
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    collect(port, os_pid, owner_ref, [], 0)
  end

  defp collect(port, os_pid, owner_ref, acc, size) do
    receive do
      {:DOWN, ^owner_ref, :process, _pid, _reason} ->
        stop(port, os_pid)
        {:error, :cancelled}

      {^port, {:data, chunk}} when size + byte_size(chunk) > @stdout_max ->
        stop(port, os_pid)
        {:error, {:stdout_too_large, @stdout_max}}

      {^port, {:data, chunk}} ->
        collect(port, os_pid, owner_ref, [acc | chunk], size + byte_size(chunk))

      {^port, {:exit_status, code}} ->
        {code, IO.iodata_to_binary(acc)}
    end
  end

  defp stop(port, os_pid) do
    Jobs.kill_tree(os_pid)
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp result({0, stdout}, _stderr), do: Handler.output(stdout)
  defp result({2, _stdout}, stderr), do: {:exit_two, stderr.()}

  defp result({code, stdout}, stderr) when is_integer(code) do
    case Handler.output(stdout) do
      {:ok, object} -> {:ok, object}
      _other -> {:error, {:exit_status, code, stderr.()}}
    end
  end

  defp result({:error, _} = error, _stderr), do: error

  defp scratch! do
    name = "yach-hook-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    dir = Path.join(System.tmp_dir!(), name)
    :ok = File.mkdir(dir)
    :ok = File.chmod(dir, 0o700)
    dir
  end
end
