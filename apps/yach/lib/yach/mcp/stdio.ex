defmodule Yach.MCP.Stdio do
  @moduledoc "Keeps MCP subprocess diagnostics off the terminal and protocol stream."

  @doc "Wraps resolved Anubis stdio options to append stderr to `log_path`."
  @spec redirect_stderr(keyword(), Path.t()) :: {:ok, keyword()} | {:error, String.t()}
  def redirect_stderr(opts, log_path) do
    command = Keyword.fetch!(opts, :command)

    with executable when not is_nil(executable) <- System.find_executable(command),
         :ok <- File.mkdir_p(Path.dirname(log_path)),
         {:ok, :ok} <- File.open(log_path, [:append], fn _file -> :ok end) do
      args = [
        "-c",
        ~s(log=$1; shift; exec "$@" 2>>"$log"),
        "yach-mcp",
        log_path,
        executable | Keyword.get(opts, :args, [])
      ]

      {:ok, Keyword.merge(opts, command: "sh", args: args)}
    else
      nil -> {:error, "Command not found: #{command}"}
      {:error, reason} -> {:error, "could not open MCP stderr log: #{:file.format_error(reason)}"}
    end
  end
end
