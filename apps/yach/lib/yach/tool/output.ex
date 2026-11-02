defmodule Yach.Tool.Output do
  @moduledoc """
  Caps tool output at the `tools.output_max_lines` and `tools.output_max_bytes`
  settings (2000 lines and 50 KB by default), keeping the tail, where errors
  and summaries usually are. A leading note says how much was dropped.
  """

  @doc "The line and byte limits."
  @spec limits() :: {pos_integer(), pos_integer()}
  def limits,
    do: {Yach.Settings.get("tools.output_max_lines"), Yach.Settings.get("tools.output_max_bytes")}

  @doc "The byte limit as text, for tool descriptions."
  @spec size() :: String.t()
  def size, do: "#{div(elem(limits(), 1), 1000)}KB"

  @doc "Keeps the last lines of `output` within the limits."
  @spec tail(String.t()) :: String.t()
  def tail(output) do
    lines = String.split(output, ~r/(?<=\n)/, trim: true)
    total = length(lines)
    {max_lines, max_bytes} = limits()
    kept = lines |> Enum.reverse() |> take(max_lines, max_bytes, 0, [])

    if length(kept) == total,
      do: output,
      else:
        "[output truncated: showing last #{length(kept)} of #{total} lines]\n" <> Enum.join(kept)
  end

  defp take([line | rest], limit, max, bytes, acc)
       when limit > 0 and (acc == [] or bytes + byte_size(line) <= max),
       do: take(rest, limit - 1, max, bytes + byte_size(line), [line | acc])

  defp take(_lines, _limit, _max, _bytes, acc), do: acc
end
