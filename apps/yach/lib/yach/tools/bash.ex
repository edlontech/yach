defmodule Yach.Tools.Bash do
  @moduledoc """
  Executes a shell command inside the session working directory.

  Output is capped by `Yach.Tool.Output.tail/1`. Standard input is closed, so
  a command that reads stdin (`cat`, `wc`, `rg` without a path) sees EOF
  instead of blocking on the port forever.
  """
  @behaviour Yach.Tool

  @impl true
  def spec do
    {max_lines, _bytes} = Yach.Tool.Output.limits()

    %Sycophant.Tool{
      name: "bash",
      description:
        "Run a shell command in the session working directory. Output keeps only the last #{max_lines} lines / 50KB, " <>
          "so pipe through head, tail or grep when you only need part of it. " <>
          "Set background: true to start a background job and keep working.",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "command" => %{"type" => "string"},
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
    {:ok, id} = Yach.Session.Jobs.start_shell(context, command)
    {:ok, %{summary: summary}} = Yach.Session.Jobs.output(context.session_id, id)

    {:ok,
     "job #{id} started (bash): #{summary}. Use the jobs tool to check it; you will be notified when it finishes."}
  end

  def call(%{"command" => command}, %{cwd: cwd}) when is_binary(command) do
    {output, code} =
      System.shell(command, cd: cwd, stderr_to_stdout: true, close_stdin: true)

    output = Yach.Tool.Output.tail(output)
    if code == 0, do: {:ok, output}, else: {:ok, output <> "\n[exit #{code}]"}
  end

  def call(_, _), do: {:error, "missing command"}
end
