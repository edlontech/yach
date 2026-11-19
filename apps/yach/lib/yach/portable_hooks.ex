defmodule Yach.PortableHooks do
  @moduledoc "Loads Yach-owned Claude Code-style hooks and translates their decisions at runtime."

  require Logger

  alias Yach.PortableHooks.Config
  alias Yach.PortableHooks.Handler
  alias Yach.PortableHooks.Transcript

  @empty %{
    decision: :none,
    reason: nil,
    updated_input: nil,
    updated_output: nil,
    contexts: [],
    system_messages: [],
    continue?: true
  }
  @blocking ~w(UserPromptSubmit PreToolUse PermissionRequest PostToolUse PostToolUseFailure
               PostToolBatch Stop SubagentStop PreCompact PreModelSwitch)
  @plain_context ~w(SessionStart UserPromptSubmit)
  @names %{"bash" => "Bash", "read" => "Read", "write" => "Write", "edit" => "Edit"}
  @file_tools ~w(read write edit)
  @rank %{none: 0, ask: 1, block: 2, deny: 3}

  @type decision :: :none | :ask | :block | :deny
  @type result :: %{
          decision: decision(),
          reason: String.t() | nil,
          updated_input: map() | nil,
          updated_output: term(),
          contexts: [String.t()],
          system_messages: [String.t()],
          continue?: boolean()
        }
  @opaque t :: %{root: Path.t(), global: [map()], project: [map()]}

  @doc "Takes a configuration snapshot. Project hooks are read only when the project is trusted."
  @spec load(Path.t(), keyword()) :: t()
  def load(cwd, opts \\ []) do
    home =
      Keyword.get_lazy(opts, :home, fn ->
        Application.get_env(:yach, :plugins_home) || System.user_home!()
      end)

    root = Path.expand(cwd)
    {global, disabled?} = Config.load(home, :global)

    project =
      if not disabled? and root != Path.expand(home) and Yach.ProjectTrust.trusted?(root),
        do: elem(Config.load(root, :project), 0),
        else: []

    %{root: root, global: global, project: project}
  end

  @doc "Whether the snapshot has any handlers, including asynchronous ones, for an event."
  @spec active?(t(), String.t()) :: boolean()
  def active?(%{global: global, project: project}, event),
    do: Enum.any?(global, &(&1.event == event)) or Enum.any?(project, &(&1.event == event))

  @doc "Returns an upper bound on the total blocking work for an event, in milliseconds."
  @spec budget(t(), String.t()) :: non_neg_integer()
  def budget(%{global: global, project: project}, event) do
    for ref <- global ++ project, ref.event == event, not async?(ref), reduce: 0 do
      total -> total + ref.timeout
    end
  end

  @doc "Runs the matching handlers and returns a single normalized event decision."
  @spec run(t(), String.t(), map(), map(), String.t() | nil) :: result()
  def run(config, event, fields, context, matcher \\ nil) do
    refs = Enum.filter(config.global ++ config.project, &(&1.event == event))

    case refs do
      [] -> @empty
      _ -> dispatch(config.root, refs, event, fields, context, matcher)
    end
  end

  defp dispatch(root, refs, event, fields, context, matcher) do
    native_tool = fields["tool_name"]
    fields = portable_fields(fields)
    values = Enum.uniq([matcher || fields["tool_name"], native_tool])

    matching =
      refs
      |> Enum.filter(fn ref ->
        Enum.any?(values, &Config.matches?(ref.matcher, &1)) and
          Config.condition?(ref.condition, fields)
      end)
      |> Enum.filter(&authorized?(&1, root))
      |> Enum.uniq_by(& &1.handler)

    {async, blocking} = Enum.split_with(matching, &async?/1)
    payload = Map.merge(fields, common_fields(event, context))
    context = Map.put(context, :project_root, root)
    Enum.each(async, &start_async(&1, payload, root, context))

    blocking
    |> Task.async_stream(&invoke(&1, payload, root, context),
      ordered: true,
      timeout: :infinity,
      max_concurrency: 12
    )
    |> Enum.zip(blocking)
    |> Enum.reduce(@empty, fn {{:ok, reply}, ref}, acc ->
      result = interpret(reply, ref, event, native_tool, context)
      Enum.each(result.system_messages, &notice(context, &1))
      merge(acc, result)
    end)
  end

  defp async?(ref), do: ref.handler["async"] == true
  defp authorized?(%{scope: :global}, _), do: true
  defp authorized?(_, root), do: Yach.ProjectTrust.trusted?(root)

  defp start_async(ref, payload, root, %{hook_tasks: tasks} = context) when not is_nil(tasks) do
    Task.Supervisor.start_child(tasks, fn ->
      context = Map.delete(context, :deadline_ms)
      reply = invoke(ref, payload, root, context)
      result = interpret(reply, ref, ref.event, nil, context)
      Enum.each(result.system_messages, &notice(context, &1))
    end)
  end

  defp start_async(ref, _payload, _root, context),
    do: notice(context, "#{ref.label}: no session supervisor for async hook")

  defp invoke(ref, payload, root, context) do
    now = System.monotonic_time(:millisecond)
    deadline = min(context[:deadline_ms] || now + ref.timeout, now + ref.timeout)
    context = Map.put(context, :deadline_ms, deadline)

    if authorized?(ref, root) and deadline > now do
      task = Task.async(fn -> safely_run(ref.handler, payload, context) end)

      case Task.yield(task, max(deadline - now, 0)) || Task.shutdown(task, :brutal_kill) do
        {:ok, reply} -> reply
        {:exit, _reason} -> {:error, "hook process exited"}
        nil -> {:error, "hook timed out"}
      end
    else
      if deadline > now, do: {:ok, %{}}, else: {:error, "hook timed out"}
    end
  end

  defp safely_run(handler, payload, context) do
    Transcript.with_view(context[:session_id], fn path ->
      Handler.run(handler, Map.put(payload, "transcript_path", path), context)
    end)
  rescue
    _ -> {:error, "hook could not run"}
  catch
    _, _ -> {:error, "hook process exited"}
  end

  defp interpret({:text, text}, _ref, event, _tool, _context) when event in @plain_context,
    do: %{@empty | contexts: nonempty(text)}

  defp interpret({:text, _}, _, _, _, _), do: @empty

  defp interpret({:exit_two, text}, _ref, event, _tool, context) do
    reason = if text == "", do: "hook exited with status 2", else: text

    if event in @blocking do
      %{@empty | decision: block_decision(event), reason: reason}
    else
      notice(context, reason)
      @empty
    end
  end

  defp interpret({:error, error}, ref, event, _tool, context) do
    reason = if is_binary(error), do: error, else: "hook execution failed"
    notice(context, "#{ref.label}: #{reason}")

    if event in @blocking and ref.handler["onFailure"] == "block",
      do: %{@empty | decision: block_decision(event), reason: reason},
      else: @empty
  end

  defp interpret({:ok, %{"ok" => false} = output}, ref, event, _tool, _context)
       when event in @blocking and event != "PermissionRequest" do
    if output["impossible"] == true and event in ["Stop", "SubagentStop"] do
      @empty
    else
      retry? = ref.handler["type"] == "agent" or ref.handler["continueOnBlock"] == true
      keep_going? = retry? or event not in ["PreToolUse", "PostToolUse"]
      %{@empty | decision: :block, reason: reason(output["reason"]), continue?: keep_going?}
    end
  end

  defp interpret({:ok, output}, ref, event, tool, context) when is_map(output) do
    specific = Map.get(output, "hookSpecificOutput", %{})

    if valid_output?(output, specific, event) do
      {decision, message} = decision(event, output, specific)

      rewrite =
        if event in ["PreToolUse", "PermissionRequest"], do: updated_input(event, specific)

      %{
        decision: decision,
        reason: message,
        updated_input: if(is_map(rewrite), do: native_input(tool, rewrite)),
        updated_output:
          if(event == "PostToolUse",
            do: Map.get(specific, "updatedToolOutput", specific["updatedMCPToolOutput"])
          ),
        contexts: nonempty(specific["additionalContext"]),
        system_messages: nonempty(output["systemMessage"]),
        continue?: output["continue"] != false
      }
    else
      interpret({:error, "invalid hook JSON output"}, ref, event, tool, context)
    end
  end

  defp valid_output?(output, specific, event) when is_map(specific) do
    specific["hookEventName"] in [nil, event] and
      output["continue"] in [nil, true, false] and
      (is_nil(specific["updatedInput"]) or is_map(specific["updatedInput"])) and
      specific["permissionDecision"] in [nil, "allow", "deny", "ask", "defer"]
  end

  defp valid_output?(_, _, _), do: false

  defp decision(event, output, specific) do
    veto =
      case event do
        "PermissionRequest" ->
          case specific["decision"] do
            %{"behavior" => "deny"} = deny -> {:deny, reason(deny["message"])}
            _ -> nil
          end

        event when event in ["PreToolUse", "PreModelSwitch"] ->
          case specific["permissionDecision"] do
            "deny" -> {:deny, reason(specific["permissionDecisionReason"])}
            "ask" -> {:ask, specific["permissionDecisionReason"]}
            _ -> nil
          end

        _ ->
          nil
      end

    veto ||
      cond do
        event in @blocking and output["decision"] == "block" -> {:block, reason(output["reason"])}
        output["continue"] == false -> {:none, reason(output["stopReason"])}
        true -> {:none, nil}
      end
  end

  defp block_decision("PermissionRequest"), do: :deny
  defp block_decision(_), do: :block

  defp updated_input("PermissionRequest", %{
         "decision" => %{"behavior" => "allow", "updatedInput" => input}
       }),
       do: input

  defp updated_input(_, specific), do: specific["updatedInput"]

  defp merge(left, right) do
    {decision, reason} =
      cond do
        @rank[right.decision] > @rank[left.decision] -> {right.decision, right.reason}
        left.reason == nil -> {left.decision, right.reason}
        true -> {left.decision, left.reason}
      end

    %{
      decision: decision,
      reason: reason,
      updated_input: left.updated_input || right.updated_input,
      updated_output:
        if(is_nil(left.updated_output), do: right.updated_output, else: left.updated_output),
      contexts: left.contexts ++ right.contexts,
      system_messages: left.system_messages ++ right.system_messages,
      continue?: left.continue? and right.continue?
    }
  end

  defp common_fields(event, context) do
    %{
      "hook_event_name" => event,
      "session_id" => context[:session_id],
      "cwd" => context[:cwd],
      "permission_mode" =>
        %{ask: "default", auto: "auto", yolo: "bypassPermissions"}[context[:mode]] || "default",
      "agent_id" => context[:agent_id],
      "agent_type" => context[:agent_type] || context[:agent]
    }
    |> Map.reject(fn {_, value} -> is_nil(value) end)
  end

  defp portable_fields(%{"tool_calls" => calls} = fields) when is_list(calls),
    do: %{fields | "tool_calls" => Enum.map(calls, &portable_fields/1)}

  defp portable_fields(%{"tool_name" => name} = fields) do
    input = fields["tool_input"]
    fields = %{fields | "tool_name" => portable_name(name)}

    if is_map(input) do
      input = if name in @file_tools, do: rename(input, "path", "file_path"), else: input
      input = if name == "edit", do: portable_edit(input), else: input
      input = if name == "bash", do: rename(input, "background", "run_in_background"), else: input
      %{fields | "tool_input" => input}
    else
      fields
    end
  end

  defp portable_fields(fields), do: fields

  defp portable_name(name) do
    cond do
      is_map_key(@names, name) -> @names[name]
      is_binary(name) and String.contains?(name, "__") -> "mcp__" <> name
      true -> name
    end
  end

  defp portable_edit(%{"edits" => [%{"old_text" => old, "new_text" => new}]} = input),
    do: input |> Map.delete("edits") |> Map.merge(%{"old_string" => old, "new_string" => new})

  defp portable_edit(input), do: input

  defp native_input("edit", %{"old_string" => old, "new_string" => new} = input) do
    input
    |> rename("file_path", "path")
    |> Map.drop(["old_string", "new_string", "replace_all"])
    |> Map.put("edits", [%{"old_text" => old, "new_text" => new}])
  end

  defp native_input("bash", input), do: rename(input, "run_in_background", "background")
  defp native_input(name, input) when name in @file_tools, do: rename(input, "file_path", "path")
  defp native_input(_name, input), do: input

  defp rename(map, old, new) do
    case Map.pop(map, old) do
      {nil, _} -> map
      {value, rest} -> Map.put(rest, new, value)
    end
  end

  defp nonempty(value) when is_binary(value) and value != "", do: [value]
  defp nonempty(_), do: []

  defp reason(text) when is_binary(text) and text != "", do: text
  defp reason(_), do: "blocked by hook"

  defp notice(%{server: server} = context, text) when not is_nil(server),
    do: Yach.UI.notify(context, text)

  defp notice(_, text), do: Logger.warning(text)
end
