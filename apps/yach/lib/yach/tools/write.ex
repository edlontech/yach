defmodule Yach.Tools.Write do
  @moduledoc "Creates or overwrites a file relative to the session working directory, creating parent directories."
  @behaviour Yach.Tool

  @impl true
  def spec do
    %Sycophant.Tool{
      name: "write",
      description:
        "Create or overwrite a file with the given content, creating parent directories",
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
    path = Path.expand(path, cwd)

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, content) do
      {:ok, "wrote #{byte_size(content)} bytes to #{path}"}
    else
      {:error, reason} -> {:error, "#{reason}: #{path}"}
    end
  end

  def call(_, _), do: {:error, "missing path or content"}
end
