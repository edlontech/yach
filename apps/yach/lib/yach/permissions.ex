defmodule Yach.Permissions do
  @moduledoc "Final tool hook: yolo bypasses checks; Cedar forbids deny, permits allow, and other calls need approval. Protected writes always need a human."
  @behaviour Yach.Hook
  alias Yach.Permissions.Policies
  alias Yach.Permissions.Request
  alias Yach.Permissions.Reviewer
  alias Yach.Permissions.Rule

  @impl true
  def call("before_tool_call", %{"tool" => tool, "call_id" => id, "arguments" => args}, context) do
    mode = Map.get(context, :mode, :ask)
    deadline = min(Map.get(context, :deadline_ms, now() + 120_000), now() + 120_000)
    context = Map.put(context, :deadline_ms, deadline)

    metadata = %{session_id: context[:session_id], tool: tool, mode: mode}

    :telemetry.span(
      [:yach, :permissions, :decide],
      metadata,
      fn ->
        {result, by, ids, rationale} =
          if mode == :yolo, do: {:ok, "yolo", [], nil}, else: evaluate(tool, args, context)

        outcome =
          case result do
            :ok -> "allow"
            {:deny, _} -> "deny"
            {:error, _} -> "error"
          end

        decision = %{
          "outcome" => outcome,
          "by" => by,
          "policies" => ids,
          "rationale" => rationale
        }

        GenServer.cast(context.server, {:permission, id, decision})
        {result, Map.merge(metadata, %{outcome: outcome, by: by})}
      end
    )
  end

  def call(_, _, _), do: :ok

  defp evaluate(tool, args, context) do
    request = Request.build(tool, args, context)
    {outcome, ids, broken} = Policies.evaluate(context.cwd, request)

    if broken == [],
      do: Yach.UI.segment(context, "permissions", nil),
      else: Yach.UI.segment(context, "permissions", "rules broken", color: :red, priority: 80)

    cond do
      outcome == :deny ->
        reason =
          if request.context["path_error"],
            do: "cannot resolve path: " <> request.context["path_error"],
            else: "denied by permission rule #{Enum.join(ids, ", ")}"

        {{:deny, reason}, "rule", ids, nil}

      outcome == :allow and not Request.protected?(request) ->
        {:ok, "rule", ids, nil}

      context[:mode] == :auto and not Request.protected?(request) ->
        auto(request, args, context, ids, broken)

      true ->
        ask_user(request, args, context, ids, broken)
    end
  end

  defp auto(request, args, context, ids, broken) do
    history = GenServer.call(context.server, :history)

    review_context = %{
      cwd: context.cwd,
      model: Reviewer.model(context.model),
      history: history,
      session_id: context[:session_id]
    }

    action = %{tool: request.resource.id, arguments: args}

    case Reviewer.review(action, review_context, min(60_000, remaining(context))) do
      {:ok, %{outcome: :allow} = verdict} ->
        {:ok, "reviewer", ids, verdict.rationale}

      {:ok, %{outcome: :deny} = verdict} ->
        note = "Auto-review flagged this (risk: #{verdict.risk_level}): #{verdict.rationale}"

        case ask_user(request, args, context, ids, broken, note) do
          {{:error, :no_client}, _, _, _} ->
            reason =
              "auto-review denied (risk: #{verdict.risk_level}): #{verdict.rationale}\n" <>
                "Do not pursue this outcome through a workaround, indirect execution or policy circumvention.\n" <>
                "Continue only with a materially safer alternative, or stop and ask the user."

            {{:deny, reason}, "reviewer", ids, verdict.rationale}

          decision ->
            decision
        end

      {:error, _} ->
        ask_user(request, args, context, ids, broken)
    end
  end

  defp ask_user(request, args, context, ids, broken, note \\ nil) do
    rule = Rule.for_request(request)
    prompt = prompt_text(request, args, note, broken)

    result =
      case Yach.UI.select(context, prompt, options_for(rule), timeout: remaining(context)) do
        {:ok, ["Allow once"]} ->
          :ok

        {:ok, ["Always allow"]} when elem(rule, 0) == :ok ->
          allow_always(rule, context)

        {:ok, ["Deny"]} ->
          {:deny, "user declined"}

        {:ok, [text]} when is_binary(text) ->
          {:deny, "user declined: " <> text}

        {:error, reason} ->
          {:error, reason}

        _ ->
          {:error, :invalid_permission_reply}
      end

    {result, "user", ids, nil}
  end

  defp options_for(rule) do
    always =
      if match?({:ok, _}, rule),
        do: [%{label: "Always allow", description: "add a rule to ~/.yach/permissions.cedar"}],
        else: []

    [%{label: "Allow once"}] ++ always ++ [%{label: "Deny"}]
  end

  defp allow_always(rule, context) do
    {:ok, text} = rule

    case Rule.append(text) do
      :ok -> :ok
      {:error, error} -> Yach.UI.notify(context, "could not save rule: " <> message(error))
    end

    :ok
  end

  defp prompt_text(request, args, note, broken) do
    prompt = prompt(request, args)
    prompt = if note, do: note <> "\n\n" <> prompt, else: prompt

    if broken == [],
      do: prompt,
      else: "Permission rules are broken:\n" <> Enum.join(broken, "\n") <> "\n\n" <> prompt
  end

  defp prompt(%{context: %{"protected" => true, "path" => path}}, _),
    do: "Edit Yach control file?\n" <> path

  defp prompt(%{resource: %{id: "bash"}}, args) do
    command =
      case args do
        %{"command" => command} when is_binary(command) -> command
        _ -> inspect(args)
      end

    "Run command?\n" <> command
  end

  defp prompt(%{resource: %{id: tool}, context: %{"path" => path}}, _)
       when tool in ["edit", "write"], do: "Write outside project?\n" <> path

  defp prompt(%{resource: %{id: tool}, context: %{"kind" => "mcp"}}, args),
    do: "Run MCP tool?\n" <> tool <> "\n" <> JSON.encode!(args)

  defp prompt(%{resource: %{id: tool}}, args),
    do: "Run tool?\n" <> tool <> "\n" <> JSON.encode!(args)

  defp remaining(context), do: max(0, min(120_000, context.deadline_ms - now()))
  defp now, do: System.monotonic_time(:millisecond)
  defp message(error) when is_exception(error), do: Exception.message(error)
  defp message(error) when is_binary(error), do: error
  defp message(error), do: inspect(error)
end
