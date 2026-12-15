defmodule Yach.Tools.Write do
  @moduledoc "Creates or overwrites a file relative to the session working directory, creating parent directories."
  @behaviour Yach.Tool

  @impl true
  def spec do
    %Sycophant.Tool{
      name: "write",
      description:
        "Create or overwrite a whole file, creating parent directories. For changes inside an existing file prefer edit",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "path" => %{"type" => "string"},
          "content" => %{"type" => "string"}
        },
        "required" => ["path", "content"]
      },
      function: nil,
      strict: false
    }
  end

  @impl true
  def call(%{"path" => path, "content" => content}, %{cwd: cwd})
      when is_binary(path) and is_binary(content) do
    Yach.Path.with_write_lock(path, cwd, &put_file(&1, path, content))
  end

  def call(_, _), do: {:error, "missing path or content"}

  defp put_file(full, path, content) do
    case File.read(full) do
      {:ok, ^content} ->
        {:ok, "unchanged #{path}"}

      {:ok, _} ->
        write(full, content, "overwrote #{path}")

      {:error, _} ->
        write(full, content, "created #{path}")
    end
  end

  defp write(full, content, verb) do
    with :ok <- File.mkdir_p(Path.dirname(full)),
         :ok <- File.write(full, content) do
      lines = content |> :binary.matches("\n") |> length()

      lines =
        if content != "" and not String.ends_with?(content, "\n"), do: lines + 1, else: lines

      {:ok, "#{verb} (#{lines} lines, #{byte_size(content)} bytes)"}
    else
      {:error, reason} -> {:error, "#{reason}: #{full}"}
    end
  end
end
