defmodule Yach.Tool.Output do
  @moduledoc """
  Caps tool output at 2000 lines and 50 KB, keeping the tail, where errors
  and summaries usually are. A leading note says how much was dropped.
  """

  @max_lines 2000
  @max_bytes 50_000

  @doc "The line and byte limits, for tool descriptions."
  @spec limits() :: {pos_integer(), pos_integer()}
  def limits, do: {@max_lines, @max_bytes}

  @doc "Keeps the last lines of `output` within the limits."
  @spec tail(String.t()) :: String.t()
  def tail(output) do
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
