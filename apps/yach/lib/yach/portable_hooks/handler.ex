defmodule Yach.PortableHooks.Handler do
  @moduledoc """
  Runs one Claude Code hook handler and returns its raw outcome.

  `handler` is a handler object from a `hooks.json` file, with string keys as
  in the Claude Code hooks reference; `"type"` picks `command`, `http`,
  `prompt`, `agent` or `mcp_tool`. `payload` is the hook's JSON input.

  Every handler runs in a linked task bounded by its `"timeout"` in seconds
  (600 for `command`, `http` and `mcp_tool`, 30 for `prompt`, 60 for
  `agent`) and by `context.deadline_ms` when set. A timed-out command loses
  its whole process tree. The caller interprets the outcome:

    * `{:ok, map}`: a JSON output object, or a `prompt`/`agent` verdict
      `%{"ok" => boolean}` with optional `"reason"` and `"impossible"`.
    * `{:text, text}`: plain output (command stdout, MCP text, an empty HTTP
      2xx body as `""`).
    * `{:exit_two, stderr}`: a command that exited with code 2.
    * `{:error, reason}`: anything else, including `{:timeout, ms}`.

  Call it from a task, never from the session server: `agent` and
  `mcp_tool` handlers go through the session's permission checks, which may
  call the server.
  """

  alias Yach.PortableHooks.Command
  alias Yach.PortableHooks.HTTP
  alias Yach.PortableHooks.MCPTool
  alias Yach.PortableHooks.Model

  @type result ::
          {:ok, map()} | {:text, String.t()} | {:exit_two, String.t()} | {:error, term()}

  @impls %{
    "command" => {Command, 600},
    "http" => {HTTP, 600},
    "mcp_tool" => {MCPTool, 600},
    "prompt" => {Model, 30},
    "agent" => {Model, 60}
  }

  @doc "Runs `handler` with `payload` as its hook input."
  @spec run(map(), map(), map()) :: result()
  def run(handler, payload, context) when is_map(handler) and is_map(payload) do
    with {:ok, impl, default} <- impl(handler),
         {:ok, timeout} <- timeout(handler, default, context) do
      context = Map.put(context, :deadline_ms, now() + timeout)
      task = Task.async(fn -> safe_run(impl, handler, payload, context) end)

      case Task.yield(task, timeout) do
        {:ok, result} ->
          result

        {:exit, reason} ->
          {:error, {:exit, reason}}

        nil ->
          Task.shutdown(task, 5_000)
          {:error, {:timeout, timeout}}
      end
    end
  end

  @doc """
  Reads hook output text the way Claude Code reads exit-0 stdout: a single
  JSON object, alone but for whitespace, is `{:ok, map}`; text that does not
  start with `{` and end with `}` is `{:text, text}`, as are JSON lines that
  set no field; anything else is a parse error.
  """
  @spec output(String.t()) :: {:ok, map()} | {:text, String.t()} | {:error, term()}
  def output(text) when is_binary(text) do
    trimmed = String.trim(text)

    with true <- String.starts_with?(trimmed, "{") and String.ends_with?(trimmed, "}"),
         {:error, error} <- JSON.decode(trimmed) do
      json_lines(text, trimmed, error)
    else
      false -> {:text, text}
      {:ok, object} when is_map(object) -> {:ok, object}
      {:ok, _other} -> {:text, text}
    end
  end

  defp json_lines(text, trimmed, error) do
    decoded = trimmed |> String.split("\n", trim: true) |> Enum.map(&JSON.decode(&1))

    cond do
      length(decoded) < 2 or not Enum.all?(decoded, &match?({:ok, _}, &1)) ->
        {:error, {:invalid_json, error}}

      Enum.any?(decoded, &match?({:ok, object} when is_map(object) and object != %{}, &1)) ->
        {:error, {:invalid_json, "several JSON values on stdout"}}

      true ->
        {:text, text}
    end
  end

  @doc """
  Replaces `$ARGUMENTS` in `prompt` with the JSON `payload`, keeping `\\$`
  as a literal `$`; appends the JSON when the placeholder is absent.
  """
  @spec arguments(String.t(), map()) :: String.t()
  def arguments(prompt, payload) do
    json = JSON.encode!(payload)

    if Regex.match?(~r/(?<!\\)\$ARGUMENTS/, prompt) do
      ~r/\\\$|\$ARGUMENTS/
      |> Regex.replace(prompt, fn
        "\\$" -> "$"
        "$ARGUMENTS" -> json
      end)
    else
      String.replace(prompt, "\\$", "$") <> "\n\n" <> json
    end
  end

  defp impl(%{"type" => type}) do
    case Map.fetch(@impls, type) do
      {:ok, {impl, default}} -> {:ok, impl, default}
      :error -> {:error, {:invalid_handler, "unknown type #{inspect(type)}"}}
    end
  end

  defp impl(_handler), do: {:error, {:invalid_handler, "missing type"}}

  defp timeout(handler, default, context) do
    case Map.get(handler, "timeout", default) do
      seconds when is_number(seconds) and seconds > 0 ->
        limit = round(seconds * 1000)

        case Map.get(context, :deadline_ms) do
          nil -> {:ok, limit}
          deadline -> remaining(limit, deadline - now())
        end

      other ->
        {:error, {:invalid_handler, "timeout must be a positive number, got #{inspect(other)}"}}
    end
  end

  defp remaining(limit, left) when left > 0, do: {:ok, min(limit, left)}
  defp remaining(_limit, _left), do: {:error, {:timeout, 0}}

  defp safe_run(impl, handler, payload, context) do
    impl.run(handler, payload, context)
  catch
    kind, reason -> {:error, Exception.format_banner(kind, reason, __STACKTRACE__)}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
