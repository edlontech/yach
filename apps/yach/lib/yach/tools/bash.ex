defmodule Yach.Tools.Bash do
  @moduledoc "Executes a shell command inside the session working directory."
  @behaviour Yach.Tool

  @impl true
  def spec do
    %Sycophant.Tool{
      name: "bash",
      description: "Run a shell command in the session working directory",
      parameters: %{
        "type" => "object",
        "properties" => %{"command" => %{"type" => "string"}},
        "required" => ["command"]
      },
      function: nil
    }
  end

  @impl true
  def call(%{"command" => command}, %{cwd: cwd}) when is_binary(command) do
    {output, code} = System.cmd("sh", ["-c", command], cd: cwd, stderr_to_stdout: true)
    if code == 0, do: {:ok, output}, else: {:ok, output <> "\n[exit #{code}]"}
  end

  def call(_, _), do: {:error, "missing command"}
end
