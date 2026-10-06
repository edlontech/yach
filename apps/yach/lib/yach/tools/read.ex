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
      {:ok, content} -> select_lines(content, args)
      {:error, :enoent} -> {:error, "no such file: #{path}"}
      {:error, reason} -> {:error, "#{reason}: #{path}"}
    end
  end

  def call(_, _), do: {:error, "missing path"}

  defp select_lines(content, args) do
    offset = Map.get(args, "offset", 1)
    limit = Map.get(args, "limit")

    cond do
      not is_integer(offset) or offset < 1 or
          (not is_nil(limit) and (not is_integer(limit) or limit < 0)) ->
        {:error, "offset must be positive and limit must be non-negative integers"}

      offset == 1 and is_nil(limit) ->
        {:ok, content}

      true ->
        lines = String.split(content, ~r/(?<=\n)/, trim: true)
        {:ok, lines |> Enum.slice(offset - 1, limit || length(lines)) |> Enum.join()}
    end
  end
end
