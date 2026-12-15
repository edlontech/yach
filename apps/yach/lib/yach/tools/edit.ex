defmodule Yach.Tools.Edit do
  @moduledoc """
  Applies one or more exact text replacements to a file relative to the
  session working directory.

  Every `old_text` is matched literally against the original file and must
  occur exactly once; edits must not overlap. All edits are validated before
  anything is written, so a bad edit leaves the file untouched. A single
  `old_text`/`new_text` pair at the top level is accepted as a one-element
  `edits` list. The result carries a plain-text diff of the change.
  """
  @behaviour Yach.Tool

  @impl true
  def spec do
    %Sycophant.Tool{
      name: "edit",
      description:
        "Replace text in a file. Each old_text must match exactly once, character for character, " <>
          "and is matched against the original file; keep it as short as uniquely possible. " <>
          "Batch all changes to one file into a single call",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "path" => %{"type" => "string"},
          "edits" => %{
            "type" => "array",
            "minItems" => 1,
            "items" => %{
              "type" => "object",
              "properties" => %{
                "old_text" => %{"type" => "string"},
                "new_text" => %{"type" => "string"}
              },
              "required" => ["old_text", "new_text"]
            }
          }
        },
        "required" => ["path", "edits"]
      },
      function: nil,
      strict: false
    }
  end

  @impl true
  def call(%{"path" => path, "edits" => edits}, %{cwd: cwd})
      when is_binary(path) and is_list(edits) and edits != [] do
    with {:ok, content, updated, matches} <-
           Yach.Path.with_write_lock(path, cwd, &replace(&1, edits)) do
      lines = Enum.map_join(matches, ", ", &line_of(content, elem(&1, 0)))
      diff = content |> TextDiff.format(updated, color: false) |> IO.iodata_to_binary()
      {:ok, "edited #{path}: #{length(matches)} replacements (lines #{lines})\n#{diff}"}
    end
  end

  def call(%{"old_text" => old, "new_text" => new} = args, ctx) do
    args
    |> Map.drop(["old_text", "new_text"])
    |> Map.put("edits", [%{"old_text" => old, "new_text" => new}])
    |> call(ctx)
  end

  def call(_, _), do: {:error, "missing path or edits"}

  defp replace(full, edits) do
    with {:ok, content} <- read(full),
         {:ok, matches} <- locate(content, edits),
         updated = apply_edits(content, matches),
         :ok <- write(full, updated) do
      {:ok, content, updated, matches}
    end
  end

  defp locate(content, edits) do
    edits
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {edit, i}, {:ok, acc} ->
      case find_once(content, edit) do
        {:ok, {start, len, new}} -> {:cont, {:ok, [{start, len, new} | acc]}}
        {:error, message} -> {:halt, {:error, "edit #{i}: #{message}"}}
      end
    end)
    |> case do
      {:ok, matches} -> check_overlap(Enum.sort(matches))
      error -> error
    end
  end

  defp find_once(_content, %{"old_text" => ""}), do: {:error, "old_text is empty"}

  defp find_once(content, %{"old_text" => old, "new_text" => new})
       when is_binary(old) and is_binary(new) do
    case :binary.matches(content, old) do
      [{start, len}] -> {:ok, {start, len, new}}
      [] -> {:error, "old_text not found"}
      matches -> {:error, "old_text matches #{length(matches)} times, must match exactly once"}
    end
  end

  defp find_once(_content, _edit), do: {:error, "needs old_text and new_text strings"}

  defp check_overlap([{s1, l1, _}, {s2, _, _} | _]) when s1 + l1 > s2,
    do: {:error, "edits overlap, each old_text must cover distinct text"}

  defp check_overlap([_ | rest] = all) when rest != [] do
    with {:ok, _} <- check_overlap(rest), do: {:ok, all}
  end

  defp check_overlap(all), do: {:ok, all}

  defp apply_edits(content, matches) do
    {io, pos} =
      Enum.reduce(matches, {[], 0}, fn {start, len, new}, {io, pos} ->
        {[io, binary_part(content, pos, start - pos), new], start + len}
      end)

    IO.iodata_to_binary([io, binary_part(content, pos, byte_size(content) - pos)])
  end

  defp line_of(content, start),
    do: (content |> binary_part(0, start) |> :binary.matches("\n") |> length()) + 1

  defp read(path) do
    case File.read(path) do
      {:ok, content} -> {:ok, content}
      {:error, :enoent} -> {:error, "no such file: #{path}"}
      {:error, reason} -> {:error, "#{reason}: #{path}"}
    end
  end

  defp write(path, content) do
    case File.write(path, content) do
      :ok -> :ok
      {:error, reason} -> {:error, "#{reason}: #{path}"}
    end
  end
end
