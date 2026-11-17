defmodule Yach.Permissions do
  @moduledoc "Final tool hook: yolo bypasses checks; Cedar forbids deny, permits allow, and other calls need approval. Protected writes always need a human."
  @behaviour Yach.Hook
  alias Yach.Permissions.Notes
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

  # A low risk rating runs even when the reviewer objects, which it does to harmless calls it
  # cannot tie to the user's request.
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
      {:ok, %{outcome: outcome, risk_level: risk} = verdict}
      when outcome == :allow or risk == "low" ->
        {:ok, "reviewer", ids, verdict.rationale}

      {:ok, %{outcome: :deny} = verdict} ->
        case ask_user(request, args, context, ids, broken, verdict) do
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

  # In auto mode decisions become review notes for the reviewer; ask mode saves exact Cedar rules.
  # Notes hold only what the user decided: a reviewer rationale in them would become its own precedent.
  defp ask_user(request, args, context, ids, broken, verdict \\ nil) do
    notes? = context[:mode] == :auto and not Request.protected?(request)
    rule = if notes?, do: :none, else: Rule.for_request(request)

    note =
      if verdict,
        do: "Auto-review flagged this (risk: #{verdict.risk_level}): #{verdict.rationale}"

    prompt = prompt_text(request, args, note, broken)

    result =
      case Yach.UI.select(context, prompt, options_for(rule, notes?), timeout: remaining(context)) do
        {:ok, ["Allow once"]} ->
          :ok

        {:ok, ["Always allow"]} when elem(rule, 0) == :ok ->
          allow_always(rule, context)

        {:ok, ["Remember for this project"]} when notes? ->
          remember(context, "allowed #{action_text(request, args)}")
          :ok

        {:ok, ["Deny"]} ->
          {:deny, "user declined"}

        {:ok, [text]} when is_binary(text) ->
          if notes?,
            do:
              remember(
                context,
                "declined #{action_text(request, args)}, saying: \"#{clip(text)}\""
              )

          {:deny, "user declined: " <> text}

        {:error, reason} ->
          {:error, reason}

        _ ->
          {:error, :invalid_permission_reply}
      end

    {result, "user", ids, nil}
  end

  defp options_for(rule, notes?) do
    always =
      cond do
        notes? ->
          [
            %{
              label: "Remember for this project",
              description: "add a note for the reviewer in ~/.yach/review_notes"
            }
          ]

        match?({:ok, _}, rule) ->
          [%{label: "Always allow", description: "add a rule to ~/.yach/permissions.cedar"}]

        true ->
          []
      end

    [%{label: "Allow once"}] ++ always ++ [%{label: "Deny"}]
  end

  defp remember(context, entry) do
    case Notes.append(context.cwd, entry) do
      :ok -> :ok
      {:error, error} -> Yach.UI.notify(context, "could not save review note: " <> message(error))
    end
  end

  defp action_text(%{context: %{"command" => command}}, _), do: "bash `#{clip(command)}`"

  defp action_text(%{resource: %{id: tool}, context: %{"path" => path}}, _),
    do: "#{tool} `#{clip(path)}`"

  defp action_text(%{resource: %{id: tool}}, args), do: "#{tool} `#{clip(JSON.encode!(args))}`"

  defp clip(text), do: text |> String.replace(~r/\s+/, " ") |> String.slice(0, 300)

  defp allow_always(rule, context) do
    {:ok, text} = rule

    case Rule.append(text) do
      :ok ->
        :ok

      {:error, error} ->
        Yach.UI.notify(context, "could not save rule; allowed once: " <> message(error))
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
  defp message(error) when is_list(error), do: Enum.map_join(error, ", ", &to_string/1)
  defp message(error), do: inspect(error)
end
