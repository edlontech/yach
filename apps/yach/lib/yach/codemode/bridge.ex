defmodule Yach.Codemode.Bridge do
  @moduledoc """
  Runs nested tool calls for a codemode script.

  The script's `Tools` module (see `Yach.Tools.Codemode`) calls these
  functions with the token the tool registered in `Yach.Codemode.Registry`.
  The token resolves to the session server and the parent call, and every
  nested call is a `{:nested_tool, parent_id, name, args}` request to the
  server, which runs it through hooks and permissions like a direct call.

  These functions run inside the sandbox process, so they do only the
  message exchange: the tool itself runs in a session task.
  """

  @typedoc "What a token resolves to."
  @type target :: %{server: pid(), parent_id: String.t(), deadline_ms: integer()}

  @doc "Runs one tool and returns its text output, or raises with the tool's error."
  @spec call(String.t(), String.t(), map()) :: String.t()
  def call(token, name, args) do
    case try_call(token, name, args) do
      {:ok, text} -> text
      {:error, message} -> raise message
    end
  end

  @doc """
  Runs one tool and returns `{:ok, text}` or `{:error, message}`, so a script,
  which cannot rescue, can go on after a failed call.
  """
  @spec try_call(String.t(), String.t(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def try_call(token, name, args), do: run(lookup(token), name, args)

  @doc """
  Runs several tools at once, at most one per scheduler at a time, and
  returns their results in order, each as `{:ok, text}` or `{:error, message}`.
  """
  @spec many(String.t(), [{String.t(), map()}]) :: [{:ok, String.t()} | {:error, String.t()}]
  def many(token, calls) when is_list(calls) do
    target = lookup(token)

    calls
    |> Task.async_stream(fn {name, args} -> run(target, name, args) end,
      ordered: true,
      max_concurrency: System.schedulers_online(),
      timeout: remaining(target),
      on_timeout: :kill_task
    )
    |> Enum.map(fn
      {:ok, result} -> result
      {:exit, _reason} -> {:error, "nested call timed out"}
    end)
  end

  def many(_token, other),
    do: raise("Tools.many expects a list of {name, args}, got #{inspect(other)}")

  defp run(target, name, args) when is_binary(name) and is_map(args) do
    if Enum.all?(Map.keys(args), &is_binary/1) do
      try do
        GenServer.call(
          target.server,
          {:nested_tool, target.parent_id, name, args},
          remaining(target)
        )
      catch
        :exit, {:timeout, _} -> {:error, "nested call #{name} timed out"}
        :exit, _reason -> {:error, "the session is gone"}
      end
    else
      {:error, "tool arguments must be a map with string keys, got #{inspect(args)}"}
    end
  end

  defp run(_target, name, args),
    do:
      {:error,
       "Tools.call expects a tool name and an arguments map, got #{inspect({name, args})}"}

  defp lookup(token) do
    case Registry.lookup(Yach.Codemode.Registry, token) do
      [{_pid, target}] -> target
      [] -> raise "no running codemode script for this token"
    end
  end

  defp remaining(%{deadline_ms: deadline}),
    do: max(deadline - System.monotonic_time(:millisecond), 0)
end
