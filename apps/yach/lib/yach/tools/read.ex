defmodule Yach.Tools.Read do
  @moduledoc "Reads a file relative to the session working directory."
  @behaviour Yach.Tool

  @impl true
  def spec do
    %Sycophant.Tool{
      name: "read",
      description: "Read a text file, optionally selecting a range of lines",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "path" => %{"type" => "string"},
          "offset" => %{"type" => "integer"},
          "limit" => %{"type" => "integer"}
        },
        "required" => ["path"]
      },
      function: nil,
      strict: false
    }
  end

  @impl true
  def call(%{"path" => path} = args, %{cwd: cwd}) when is_binary(path) do
    path = Path.expand(path, cwd)

    case File.read(path) do
      {:ok, content} -> select_lines(content, Map.get(args, "offset", 1), Map.get(args, "limit"))
      {:error, :enoent} -> {:error, "no such file: #{path}"}
      {:error, reason} -> {:error, "#{reason}: #{path}"}
    end
  end

  def call(_, _), do: {:error, "missing path"}

  defp select_lines(content, 1, nil), do: {:ok, content}

  defp select_lines(content, offset, limit)
       when is_integer(offset) and offset > 0 and
              (is_nil(limit) or (is_integer(limit) and limit >= 0)) do
    lines = String.split(content, ~r/(?<=\n)/, trim: true)
    {:ok, lines |> Enum.slice(offset - 1, limit || length(lines)) |> Enum.join()}
  end

  defp select_lines(_content, _offset, _limit),
    do: {:error, "offset must be positive and limit must be non-negative integers"}
end
