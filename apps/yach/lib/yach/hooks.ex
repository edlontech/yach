defmodule Yach.Hooks do
  @moduledoc """
  Runs the ordered blocking hook chain for a tool call, model request or compaction.

  Hooks come from a catalog snapshot in effective order; the built-in
  `Yach.Permissions` is appended last for `before_tool_call` when the
  snapshot enables safety. Every hook runs in its own linked task with its
  declared timeout: remote hooks through `Yach.Plugin.Call`, local ones
  through `Task.async`. A `{:continue, changes}` holds only the fields to
  replace, which must be among the event's mutable fields, and for tools the
  new arguments must satisfy the tool's schema. Veto, error, crash, bad
  return or timeout stops the chain and the action fails closed.
  """

  alias Yach.Error.Hook.Denied
  alias Yach.Error.Hook.Failed
  alias Yach.Error.Hook.Timeout
  alias Yach.Plugin.Call
  alias Yach.Tool.Schema

  @safety %{
    plugin_id: "core",
    hook_id: "safety",
    event: "before_tool_call",
    timeout: 120_000,
    node: :local,
    module: Yach.Permissions
  }

  @type hook_ref :: Yach.Plugins.hook_ref() | %{node: :local, module: module()}

  @doc "The sum of the timeouts of the hooks that run for `event`."
  @spec budget(Yach.Plugins.snapshot(), String.t()) :: non_neg_integer()
  def budget(snapshot, event),
    do: snapshot |> chain(event) |> Enum.map(& &1.timeout) |> Enum.sum()

  @spec chain(Yach.Plugins.snapshot(), String.t()) :: [hook_ref()]
  defp chain(snapshot, event) do
    hooks = Enum.filter(snapshot.hooks, &(&1.event == event))
    if snapshot.safety and event == "before_tool_call", do: hooks ++ [@safety], else: hooks
  end

  @doc """
  Runs `before_tool_call` for `call`, already resolved to `entry` by the
  caller; returns the effective arguments and the last hook that changed them.
  """
  @spec before_tool(
          Yach.Plugins.snapshot(),
          Yach.Tool.Entry.t(),
          %{id: String.t(), name: String.t(), arguments: map()},
          map()
        ) ::
          {:ok, map(), String.t() | nil} | {:error, Exception.t()}
  def before_tool(snapshot, entry, call, context) do
    with {:ok, schema} <- resolve_schema(entry),
         payload = %{"tool" => call.name, "call_id" => call.id, "arguments" => call.arguments},
         {:ok, payload, hook_id} <-
           run_chain(
             snapshot,
             "before_tool_call",
             payload,
             context,
             &validate_arguments(schema, &1)
           ) do
      {:ok, payload["arguments"], hook_id}
    end
  end

  @doc "Runs `before_model_request`; returns the effective system prompt and context blocks."
  @spec before_model(Yach.Plugins.snapshot(), map(), map()) ::
          {:ok, %{system_prompt: String.t() | nil, context: [String.t()]}}
          | {:error, Exception.t()}
  def before_model(snapshot, payload, context) do
    with {:ok, payload, _hook_id} <-
           run_chain(snapshot, "before_model_request", payload, context, &validate_model/1) do
      {:ok, %{system_prompt: payload["system_prompt"], context: payload["context"]}}
    end
  end

  @doc "Runs `before_compact`; returns the effective instructions and replacement summary."
  @spec before_compact(Yach.Plugins.snapshot(), map(), map()) ::
          {:ok, %{instructions: String.t() | nil, summary: String.t() | nil}}
          | {:error, Exception.t()}
  def before_compact(snapshot, payload, context) do
    with {:ok, payload, _hook_id} <-
           run_chain(snapshot, "before_compact", payload, context, &validate_compact/1) do
      {:ok, %{instructions: payload["instructions"], summary: payload["summary"]}}
    end
  end

  @doc """
  Checks `arguments` against the schema of `entry`, as for a rewriting hook;
  a mismatch is a `Yach.Error.Hook.Failed` naming `hook_id`.
  """
  @spec check_arguments(Yach.Tool.Entry.t(), map(), String.t()) :: :ok | {:error, Exception.t()}
  def check_arguments(entry, arguments, hook_id) do
    with {:ok, schema} <- resolve_schema(entry) do
      case validate_arguments(schema, %{"arguments" => arguments}) do
        :ok -> :ok
        reason -> {:error, %Failed{hook_id: hook_id, reason: reason}}
      end
    end
  end

  defp resolve_schema(entry) do
    case Schema.resolve(entry.spec.parameters) do
      {:ok, schema} ->
        {:ok, schema}

      {:error, message} ->
        {:error, %Failed{hook_id: nil, reason: "invalid tool schema: #{message}"}}
    end
  end

  defp run_chain(snapshot, event, payload, context, validate) do
    mutable = Yach.Hook.mutable_fields(event)

    Enum.reduce_while(chain(snapshot, event), {:ok, payload, nil}, fn hook,
                                                                      {:ok, payload, last} ->
      case run_hook(hook, event, payload, context) do
        :ok ->
          {:cont, {:ok, payload, last}}

        {:continue, changes} when is_map(changes) ->
          continue(hook, payload, changes, mutable, validate)

        {:deny, reason} when is_binary(reason) ->
          {:halt, {:error, %Denied{hook_id: hook.hook_id, reason: reason}}}

        {:error, %Timeout{} = error} ->
          {:halt, {:error, error}}

        {:error, reason} ->
          {:halt, {:error, %Failed{hook_id: hook.hook_id, reason: reason}}}

        other ->
          {:halt,
           {:error, %Failed{hook_id: hook.hook_id, reason: "bad return #{inspect(other)}"}}}
      end
    end)
  end

  defp continue(hook, payload, changes, mutable, validate) do
    next = Map.merge(payload, changes)

    cond do
      (fixed = Map.keys(changes) -- mutable) != [] ->
        reason = "cannot change #{Enum.map_join(fixed, ", ", &to_string/1)}"
        {:halt, {:error, %Failed{hook_id: hook.hook_id, reason: reason}}}

      (reason = validate.(next)) != :ok ->
        {:halt, {:error, %Failed{hook_id: hook.hook_id, reason: reason}}}

      true ->
        {:cont, {:ok, next, hook.hook_id}}
    end
  end

  defp validate_arguments(schema, %{"arguments" => arguments}) when is_map(arguments) do
    case Schema.validate(schema, arguments) do
      :ok -> :ok
      {:error, errors} -> "arguments do not satisfy schema: #{Enum.join(errors, "; ")}"
    end
  end

  defp validate_arguments(_schema, _payload), do: "arguments must be a map"

  defp validate_model(%{"system_prompt" => prompt, "context" => context})
       when (is_binary(prompt) or is_nil(prompt)) and is_list(context) do
    if Enum.all?(context, &is_binary/1), do: :ok, else: "context must be a list of strings"
  end

  defp validate_model(_payload), do: "system_prompt must be a string or nil and context a list"

  defp validate_compact(%{"summary" => summary, "instructions" => instructions})
       when (is_nil(summary) or (is_binary(summary) and summary != "")) and
              (is_nil(instructions) or is_binary(instructions)),
       do: :ok

  defp validate_compact(_payload),
    do: "summary must be a non-empty string or nil and instructions a string or nil"

  defp run_hook(%{node: :local, module: module} = hook, event, payload, context) do
    span(hook, event, fn ->
      task = Task.async(fn -> safe_call(module, event, payload, context) end)

      case Task.yield(task, hook.timeout) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> result
        {:exit, reason} -> {:error, reason}
        nil -> {:error, %Timeout{hook_id: hook.hook_id, timeout: hook.timeout}}
      end
    end)
  end

  defp run_hook(%{node: node} = hook, event, payload, context) do
    span(hook, event, fn ->
      context = Map.put(context, :source, hook.plugin_id)

      case Call.hook(node, "hook:" <> hook.hook_id, event, payload, context, hook.timeout) do
        {:error, %Yach.Error.Plugin.CallbackTimeout{timeout: timeout}} ->
          {:error, %Timeout{hook_id: hook.hook_id, timeout: timeout}}

        result ->
          result
      end
    end)
  end

  defp safe_call(module, event, payload, context) do
    module.call(event, payload, context)
  catch
    kind, reason -> {:error, Exception.format_banner(kind, reason)}
  end

  defp span(hook, event, fun) do
    metadata = %{plugin_id: hook.plugin_id, hook_id: hook.hook_id, event: event}

    :telemetry.span([:yach, :hook], metadata, fn ->
      result = fun.()
      {result, Map.put(metadata, :outcome, outcome(result))}
    end)
  end

  defp outcome(:ok), do: :ok
  defp outcome({:continue, _}), do: :continue
  defp outcome({:deny, _}), do: :deny
  defp outcome({:error, _}), do: :error
  defp outcome(_), do: :bad_return
end
