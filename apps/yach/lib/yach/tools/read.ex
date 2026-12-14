defmodule Yach.Tools.Read do
  @moduledoc """
  Reads a file or lists a directory relative to the session working directory.

  Text output is capped by `Yach.Tool.Output.limits/0` per call. Read a single
  slice with `offset` and `limit`, or request separate, ordered `ranges`. Range
  headings and separators count toward the budget. A trailing note identifies
  where a cut occurred. Set `line_numbers` to prefix text with its original
  line numbers.

  An image file (see `Yach.Prompt.Images`) returns a one-line summary and the
  picture, which reaches the model after the turn's tool results.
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
        "Read a text file (or list a directory). Up to #{max_lines} lines / #{Output.size()} per call. " <>
          "Use offset/limit or ordered, disjoint ranges for large files. A trailing note identifies truncated output. " <>
          "PNG, JPEG, GIF and WebP images up to 5 MB are shown to you as pictures",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "path" => %{"type" => "string"},
          "line_numbers" => %{
            "type" => "boolean",
            "description" => "Prefix text lines with their original line numbers, default false"
          },
          "offset" => %{"type" => "integer", "description" => "1-based first line, default 1"},
          "limit" => %{
            "type" => "integer",
            "description" => "max lines to return, default #{max_lines}"
          },
          "ranges" => %{
            "type" => "array",
            "description" =>
              "Ordered, non-overlapping inclusive line ranges; do not combine with offset or limit",
            "minItems" => 1,
            "items" => %{
              "type" => "object",
              "properties" => %{
                "start" => %{
                  "type" => "integer",
                  "minimum" => 1,
                  "description" => "1-based first line"
                },
                "end" => %{
                  "type" => "integer",
                  "minimum" => 1,
                  "description" => "1-based last line"
                }
              },
              "required" => ["start", "end"],
              "additionalProperties" => false
            }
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
    {max_lines, _} = limits = Output.limits()

    with {:ok, numbered?} <- line_numbers(args),
         {:ok, selection} <- selection(args, max_lines) do
      read_path(Path.expand(path, cwd), selection, limits, numbered?)
    end
  end

  def call(_, _), do: {:error, "missing path"}

  defp line_numbers(args) do
    case Map.get(args, "line_numbers", false) do
      numbered? when is_boolean(numbered?) -> {:ok, numbered?}
      _ -> {:error, "line_numbers must be a boolean"}
    end
  end

  defp selection(%{"ranges" => ranges} = args, _max_lines) do
    cond do
      Map.has_key?(args, "offset") or Map.has_key?(args, "limit") ->
        {:error, "ranges cannot be combined with offset or limit"}

      match?([_ | _], ranges) and ordered_ranges?(ranges, 0) ->
        {:ok, {:ranges, ranges}}

      true ->
        {:error,
         "ranges must be a nonempty array of ordered, disjoint positive integer start/end pairs"}
    end
  end

  defp selection(args, max_lines) do
    offset = Map.get(args, "offset", 1)
    limit = Map.get(args, "limit", max_lines)

    if is_integer(offset) and offset > 0 and is_integer(limit) and limit >= 0,
      do: {:ok, {:slice, offset, min(limit, max_lines)}},
      else: {:error, "offset must be positive and limit must be non-negative integers"}
  end

  defp ordered_ranges?([%{"start" => first, "end" => last} = range | rest], prev)
       when map_size(range) == 2 and is_integer(first) and is_integer(last) and first > prev and
              last >= first,
       do: ordered_ranges?(rest, last)

  defp ordered_ranges?([], _prev), do: true
  defp ordered_ranges?(_, _prev), do: false

  defp read_path(path, selection, limits, numbered?) do
    text_only? = numbered? or match?({:ranges, _}, selection)

    cond do
      File.dir?(path) ->
        if text_only?,
          do: {:error, "ranges and line_numbers apply to text files only"},
          else: list_dir(path)

      Images.media_type(path) ->
        if text_only?,
          do: {:error, "ranges and line_numbers apply to text files only"},
          else: read_image(path)

      true ->
        with {:ok, content} <- read(path), do: select_text(content, selection, limits, numbered?)
    end
  end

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

      {:ok, "[image #{image.media_type}, #{kb} kB: #{path}; shown after the tool results]",
       [image]}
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

  defp select_text("", {:slice, 1, _limit}, _limits, _numbered?), do: {:ok, "(empty file)"}

  defp select_text(content, {:slice, offset, limit}, {_max_lines, max_bytes}, numbered?) do
    lines = split_lines(content)
    total = length(lines)

    if offset > total do
      {:error, "offset #{offset} is past the end of the file (#{total} lines)"}
    else
      {taken, shown, _bytes} =
        lines
        |> Enum.drop(offset - 1)
        |> number_lines(offset, numbered?)
        |> take(limit, max_bytes, true)

      last = offset + shown - 1
      output = Enum.join(taken)

      if last < total,
        do:
          {:ok,
           output <> "\n[lines #{offset}-#{last} of #{total}; continue with offset=#{last + 1}]"},
        else: {:ok, output}
    end
  end

  defp select_text(content, {:ranges, ranges}, limits, numbered?) do
    lines = split_lines(content)
    total = length(lines)

    case Enum.find(ranges, &(&1["start"] > total)) do
      %{"start" => first} ->
        {:error, "range start #{first} is past the end of the file (#{total} lines)"}

      nil ->
        spans = Enum.map(ranges, &{&1["start"], min(&1["end"], total)})
        blocks = range_blocks(spans, {lines, 1}, limits, numbered?, [])
        {:ok, blocks |> Enum.reverse() |> Enum.intersperse("\n") |> IO.iodata_to_binary()}
    end
  end

  defp split_lines(content), do: String.split(content, ~r/(?<=\n)/, trim: true)

  defp range_blocks([], _source, _limits, _numbered?, blocks), do: blocks

  defp range_blocks(
         [{first, last} | rest],
         {lines, cursor},
         {limit, max_bytes},
         numbered?,
         blocks
       ) do
    lines = Enum.drop(lines, first - cursor)
    count = last - first + 1
    separator = if blocks == [], do: "", else: "\n"
    heading = "[lines #{first}-#{last}]\n"
    limit = limit - 1 - byte_size(separator)
    max_bytes = max_bytes - byte_size(heading) - byte_size(separator)

    {taken, shown, bytes} =
      lines |> number_lines(first, numbered?) |> take(min(limit, count), max_bytes, false)

    next = first + shown
    blocks = if shown == 0, do: blocks, else: [[heading, taken] | blocks]

    if shown < count do
      ["[ranges truncated by output limits; first omitted line #{next}]" | blocks]
    else
      range_blocks(
        rest,
        {Enum.drop(lines, shown), next},
        {limit - shown, max_bytes - bytes},
        numbered?,
        blocks
      )
    end
  end

  defp number_lines(lines, offset, true),
    do: Stream.with_index(lines, fn line, index -> "#{offset + index}: #{line}" end)

  defp number_lines(lines, _offset, false), do: lines

  defp take(lines, limit, max_bytes, oversized_first?) do
    {taken, shown, bytes} =
      Enum.reduce_while(lines, {[], 0, 0}, fn line, {acc, shown, bytes} = state ->
        next_bytes = bytes + byte_size(line)

        if shown < limit and (next_bytes <= max_bytes or (shown == 0 and oversized_first?)),
          do: {:cont, {[line | acc], shown + 1, next_bytes}},
          else: {:halt, state}
      end)

    {Enum.reverse(taken), shown, bytes}
  end
end
