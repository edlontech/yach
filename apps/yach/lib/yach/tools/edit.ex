defmodule Yach.Tools.Edit do
  @moduledoc """
  Replaces one exact occurrence of text in a file relative to the session working directory.

  `old_text` is matched literally and must occur exactly once; there is no
  fuzzy or whitespace-normalized matching.
  """
  @behaviour Yach.Tool

  @impl true
  def spec do
    %Sycophant.Tool{
      name: "edit",
      description:
        "Replace old_text with new_text in a file. old_text must match exactly once, character for character",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "path" => %{"type" => "string"},
          "old_text" => %{"type" => "string"},
          "new_text" => %{"type" => "string"}
        },
        "required" => ["path", "old_text", "new_text"]
      },
      function: nil,
      strict: false
    }
  end

  @impl true
  def call(%{"path" => path, "old_text" => old, "new_text" => new}, %{cwd: cwd})
      when is_binary(path) and is_binary(old) and is_binary(new) do
    path = Path.expand(path, cwd)

    with {:ok, content} <- read(path),
         {:ok, {start, _}} <- find_once(content, old),
         :ok <- write(path, String.replace(content, old, new)) do
      line = content |> binary_part(0, start) |> :binary.matches("\n") |> length()
      {:ok, "replaced 1 occurrence at line #{line + 1}"}
    end
  end

  def call(_, _), do: {:error, "missing path, old_text or new_text"}

  defp find_once(_content, ""), do: {:error, "old_text is empty"}

  defp find_once(content, old) do
    case :binary.matches(content, old) do
      [match] -> {:ok, match}
      [] -> {:error, "old_text not found"}
      matches -> {:error, "old_text matches #{length(matches)} times, must match exactly once"}
    end
  end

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
