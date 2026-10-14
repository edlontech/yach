defmodule Yach.Tools.Read do
  @moduledoc """
  Reads a file or lists a directory relative to the session working directory.

  Output is capped at 2000 lines and 50 KB per call. When a file is cut,
  a trailing note tells the model which lines it saw and the offset to
  continue from, so it never needs to re-read what it already has.
  """
  @behaviour Yach.Tool

  @max_lines 2000
  @max_bytes 50_000

  @impl true
  def spec do
    %Sycophant.Tool{
      name: "read",
      description:
        "Read a text file (or list a directory). Returns at most #{@max_lines} lines / 50KB per call; " <>
          "a trailing note gives the next offset when the file was cut. Use offset/limit for large files",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "path" => %{"type" => "string"},
          "offset" => %{"type" => "integer", "description" => "1-based first line, default 1"},
          "limit" => %{
            "type" => "integer",
            "description" => "max lines to return, default #{@max_lines}"
          }
        },
        "required" => ["path"]
      },
      function: nil,
      strict: false
    }
  end

  @impl true
  def call(%{"path" => path} = args, %{cwd: cwd}) when is_binary(path) do
    full = Path.expand(path, cwd)
    offset = Map.get(args, "offset", 1)
    limit = Map.get(args, "limit", @max_lines)

    cond do
      not (is_integer(offset) and offset > 0 and is_integer(limit) and limit >= 0) ->
        {:error, "offset must be positive and limit must be non-negative integers"}

      File.dir?(full) ->
        list_dir(full)

      true ->
        with {:ok, content} <- read(full),
             do: select_lines(content, offset, min(limit, @max_lines))
    end
  end

  def call(_, _), do: {:error, "missing path"}

  defp read(path) do
    case File.read(path) do
      {:ok, content} ->
        if binary?(content), do: {:error, "binary file: #{path}"}, else: {:ok, content}

      {:error, :enoent} ->
        {:error, "no such file: #{path}"}

      {:error, reason} ->
        {:error, "#{reason}: #{path}"}
    end
  end

  defp binary?(content),
    do: content |> binary_part(0, min(byte_size(content), 8000)) |> String.contains?(<<0>>)

  defp list_dir(path) do
    entries =
      path
      |> File.ls!()
      |> Enum.sort()
      |> Enum.map_join("\n", &if(File.dir?(Path.join(path, &1)), do: &1 <> "/", else: &1))

    {:ok, if(entries == "", do: "(empty directory)", else: entries)}
  end

  defp select_lines("", 1, _limit), do: {:ok, "(empty file)"}

  defp select_lines(content, offset, limit) do
    lines = String.split(content, ~r/(?<=\n)/, trim: true)
    total = length(lines)

    if offset > total do
      {:error, "offset #{offset} is past the end of the file (#{total} lines)"}
    else
      {taken, shown} = lines |> Enum.drop(offset - 1) |> take(limit, 0, [])
      last = offset + shown - 1
      output = Enum.join(taken)

      if last < total,
        do:
          {:ok,
           output <> "\n[lines #{offset}-#{last} of #{total}; continue with offset=#{last + 1}]"},
        else: {:ok, output}
    end
  end

  defp take([line | rest], limit, bytes, acc)
       when limit > 0 and (acc == [] or bytes + byte_size(line) <= @max_bytes),
       do: take(rest, limit - 1, bytes + byte_size(line), [line | acc])

  defp take(_lines, _limit, _bytes, acc), do: {Enum.reverse(acc), length(acc)}
end
