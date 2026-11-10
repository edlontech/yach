defmodule Yach.Tools.Read do
  @moduledoc """
  Reads a file or lists a directory relative to the session working directory.

  Output is capped by `Yach.Tool.Output.limits/0` per call. When a file is cut,
  a trailing note tells the model which lines it saw and the offset to
  continue from, so it never needs to re-read what it already has.

  An image file (see `Yach.Prompt.Images`) returns a one-line summary; the
  session server then sends the picture itself to the model in a user
  message after the turn's tool results, since tool results are text only.
  """
  @behaviour Yach.Tool
  alias Yach.Prompt.Images
  alias Yach.Tool.Output

  @impl true
  def spec do
    {max_lines, _bytes} = Output.limits()

    %Sycophant.Tool{
      name: "read",
      description:
        "Read a text file (or list a directory). Returns at most #{max_lines} lines / #{Output.size()} per call; " <>
          "a trailing note gives the next offset when the file was cut. Use offset/limit for large files. " <>
          "PNG, JPEG, GIF and WebP images up to 5 MB are shown to you as pictures",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "path" => %{"type" => "string"},
          "offset" => %{"type" => "integer", "description" => "1-based first line, default 1"},
          "limit" => %{
            "type" => "integer",
            "description" => "max lines to return, default #{max_lines}"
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
    {max_lines, max_bytes} = Output.limits()
    limit = Map.get(args, "limit", max_lines)

    cond do
      not (is_integer(offset) and offset > 0 and is_integer(limit) and limit >= 0) ->
        {:error, "offset must be positive and limit must be non-negative integers"}

      File.dir?(full) ->
        list_dir(full)

      Images.media_type(full) ->
        read_image(full)

      true ->
        with {:ok, content} <- read(full),
             do: select_lines(content, offset, min(limit, max_lines), max_bytes)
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

  defp read_image(path) do
    with {:ok, image} <- Images.read(path) do
      kb = div(byte_size(image.data) * 3, 4 * 1024)
      {:ok, "[image #{image.media_type}, #{kb} kB: #{path}; shown after the tool results]"}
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

  defp select_lines("", 1, _limit, _max_bytes), do: {:ok, "(empty file)"}

  defp select_lines(content, offset, limit, max_bytes) do
    lines = String.split(content, ~r/(?<=\n)/, trim: true)
    total = length(lines)

    if offset > total do
      {:error, "offset #{offset} is past the end of the file (#{total} lines)"}
    else
      {taken, shown} = lines |> Enum.drop(offset - 1) |> take(limit, max_bytes, 0, [])
      last = offset + shown - 1
      output = Enum.join(taken)

      if last < total,
        do:
          {:ok,
           output <> "\n[lines #{offset}-#{last} of #{total}; continue with offset=#{last + 1}]"},
        else: {:ok, output}
    end
  end

  defp take([line | rest], limit, max, bytes, acc)
       when limit > 0 and (acc == [] or bytes + byte_size(line) <= max),
       do: take(rest, limit - 1, max, bytes + byte_size(line), [line | acc])

  defp take(_lines, _limit, _max, _bytes, acc), do: {Enum.reverse(acc), length(acc)}
end
