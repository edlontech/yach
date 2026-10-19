defmodule Yach.Tools.Bash do
  @moduledoc """
  Executes a shell command inside the session working directory.

  Output is capped at 2000 lines and 50 KB, keeping the tail, where errors
  and summaries usually are. A leading note says how much was dropped.

  Standard input is closed, so a command that reads stdin (`cat`, `wc`,
  `rg` without a path) sees EOF instead of blocking on the port forever.
  """
  @behaviour Yach.Tool

  @max_lines 2000
  @max_bytes 50_000

  @impl true
  def spec do
    %Sycophant.Tool{
      name: "bash",
      description:
        "Run a shell command in the session working directory. Output keeps only the last #{@max_lines} lines / 50KB, " <>
          "so pipe through head, tail or grep when you only need part of it",
      parameters: %{
        "type" => "object",
        "properties" => %{"command" => %{"type" => "string"}},
        "required" => ["command"]
      },
      function: nil
    }
  end

  @impl true
  def call(%{"command" => command}, %{cwd: cwd}) when is_binary(command) do
    {output, code} =
      System.shell(command, cd: cwd, stderr_to_stdout: true, close_stdin: true)

    output = truncate(output)
    if code == 0, do: {:ok, output}, else: {:ok, output <> "\n[exit #{code}]"}
  end

  def call(_, _), do: {:error, "missing command"}

  defp truncate(output) do
    lines = String.split(output, ~r/(?<=\n)/, trim: true)
    total = length(lines)
    kept = lines |> Enum.reverse() |> take(@max_lines, 0, [])

    if length(kept) == total,
      do: output,
      else:
        "[output truncated: showing last #{length(kept)} of #{total} lines]\n" <> Enum.join(kept)
  end

  defp take([line | rest], limit, bytes, acc)
       when limit > 0 and (acc == [] or bytes + byte_size(line) <= @max_bytes),
       do: take(rest, limit - 1, bytes + byte_size(line), [line | acc])

  defp take(_lines, _limit, _bytes, acc), do: acc
end
