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
          cond do
            match?(%{panel_run: :source, hook_ask: ask} when ask not in [nil, false], context) ->
              {{:deny, "panel sources cannot ask; run it as an action or adjust the hook"},
               "panel", [], nil}

            mode == :yolo and context[:hook_ask] ->
              ask_only(tool, args, context)

            mode == :yolo ->
              {:ok, "yolo", [], nil}

            true ->
              evaluate(tool, args, context)
          end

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

  @doc """
  Asks the user about a call a PreToolUse hook flagged with `:hook_ask` in
  `context`, without consulting rules; used when the safety hook is off.
  Returns `:ok`, `{:deny, reason}` or `{:error, reason}`.
  """
  @spec ask(String.t(), map(), map()) :: :ok | {:deny, String.t()} | {:error, term()}
  def ask(tool, args, context) do
    deadline = min(Map.get(context, :deadline_ms, now() + 120_000), now() + 120_000)

    {result, _by, _ids, _rationale} =
      ask_only(tool, args, Map.put(context, :deadline_ms, deadline))

    result
  end

  defp ask_only(tool, args, context),
    do: tool |> Request.build(args, context) |> ask_user(args, context, [], [])

  defp evaluate(tool, args, context) do
    request = Request.build(tool, args, context)
    {outcome, ids, broken} = Policies.evaluate(context.cwd, request)

    if broken == [],
      do: Yach.UI.segment(context, "permissions", nil),
      else: Yach.UI.segment(context, "permissions", "rules broken", color: :red, priority: 80)

    cond do
      outcome == :deny ->
        {{:deny, deny_reason(request, ids)}, "rule", ids, nil}

      context[:panel_run] in [:source, :action] ->
        evaluate_panel_run(request, tool, args, context, {outcome, ids, broken})

      true ->
        evaluate_without_grant(request, args, context, {outcome, ids, broken})
    end
  end

  defp evaluate_panel_run(request, tool, args, context, {_outcome, ids, _broken} = evaluation) do
    protected? = Request.protected?(request)
    approved? = approved_call?(tool, args, context)

    cond do
      context[:panel_run] == :source and protected? ->
        {{:deny, "panel sources cannot ask; run it as an action or adjust the hook"}, "panel",
         ids, nil}

      context[:panel_run] == :source and not approved? ->
        {{:deny, "panel run changed after approval"}, "panel", ids, nil}

      approved? and not protected? and !context[:hook_ask] ->
        {:ok, "panel grant", ids, nil}

      true ->
        evaluate_without_grant(request, args, context, evaluation)
    end
  end

  # A panel grant covers only the call the user approved, as resolved before
  # any hook ran: a hook that changes the call voids it.
  defp approved_call?(tool, args, context),
    do: Yach.Panel.digest(%{"tool" => tool, "arguments" => args}) == context[:panel_digest]

  defp evaluate_without_grant(request, args, context, {outcome, ids, broken}) do
    cond do
      context[:hook_ask] ->
        ask_user(request, args, context, ids, broken)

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

            permission_denied(request, args, context, reason)
            {{:deny, reason}, "reviewer", ids, verdict.rationale}

          decision ->
            decision
        end

      {:error, _} ->
        ask_user(request, args, context, ids, broken)
    end
  end

  # In auto mode decisions become review notes for the reviewer, except that remembering an MCP
  # tool or an A2A agent saves its project-wide Cedar rule; ask mode saves exact Cedar rules.
  # Notes hold only what the user decided, never the reviewer's concern: a quoted concern reads
  # as project policy to the reviewer, whatever label it carries.
  defp ask_user(request, args, context, ids, broken, verdict \\ nil) do
    case permission_request(request, args, context) do
      {:deny, reason} -> {{:deny, reason}, "hook", ids, nil}
      :ok -> dialog(request, args, context, ids, broken, verdict)
    end
  end

  # PermissionRequest hooks see every dialog before it opens and may only
  # deny it; an allow from a hook never replaces the user's answer.
  defp permission_request(request, args, %{portable_hooks: config} = context) do
    with true <- Yach.PortableHooks.active?(config, "PermissionRequest"),
         result =
           Yach.PortableHooks.run(
             config,
             "PermissionRequest",
             hook_fields(request, args, context),
             context
           ),
         true <- result.decision in [:deny, :block] do
      {:deny, result.reason || "denied by a PermissionRequest hook"}
    else
      false -> :ok
    end
  end

  defp permission_request(_request, _args, _context), do: :ok

  defp permission_denied(request, args, %{portable_hooks: config} = context, reason) do
    if Yach.PortableHooks.active?(config, "PermissionDenied") do
      fields = Map.put(hook_fields(request, args, context), "reason", reason)
      result = Yach.PortableHooks.run(config, "PermissionDenied", fields, context)

      if result.contexts != [],
        do: GenServer.cast(context.server, {:hook_context, result.contexts})
    end

    :ok
  end

  defp permission_denied(_request, _args, _context, _reason), do: :ok

  defp hook_fields(request, args, context),
    do: %{
      "tool_name" => request.resource.id,
      "tool_input" => args,
      "tool_use_id" => context[:tool_call_id]
    }

  defp deny_reason(%{context: %{"path_error" => error}}, _ids) when is_binary(error),
    do: "cannot resolve path: " <> error

  defp deny_reason(_request, ids), do: "denied by permission rule #{Enum.join(ids, ", ")}"

  defp dialog(request, args, context, ids, broken, verdict) do
    notes? = context[:mode] == :auto and not Request.protected?(request)
    rule = Rule.for_request(request)
    tool_rule? = notes? and request.context["kind"] in ["mcp", "a2a"] and match?({:ok, _}, rule)
    prompt = prompt_text(request, args, dialog_note(verdict, context), broken)
    options = options_for(rule, notes?, tool_rule?)

    result =
      context
      |> Yach.UI.select(prompt, options, timeout: remaining(context))
      |> dialog_reply(request, args, context, {rule, notes?, tool_rule?})

    {result, "user", ids, nil}
  end

  defp dialog_reply({:ok, ["Allow once"]}, _request, _args, _context, _choice), do: :ok

  defp dialog_reply(
         {:ok, ["Always allow"]},
         _request,
         _args,
         context,
         {{:ok, _} = rule, false, _}
       ),
       do: allow_always(rule, context)

  defp dialog_reply(
         {:ok, ["Remember for this project"]},
         _request,
         _args,
         context,
         {rule, _, true}
       ),
       do: allow_always(rule, context)

  defp dialog_reply({:ok, ["Remember for this project"]}, request, args, context, {_, true, _}) do
    remember(context, "allowed #{action_text(request, args)}")
    :ok
  end

  defp dialog_reply({:ok, ["Deny"]}, _request, _args, _context, _choice),
    do: {:deny, "user declined"}

  defp dialog_reply({:ok, [text]}, request, args, context, {_, notes?, _}) when is_binary(text) do
    if notes?,
      do: remember(context, "declined #{action_text(request, args)}, saying: \"#{clip(text)}\"")

    {:deny, "user declined: " <> text}
  end

  defp dialog_reply({:error, reason}, _request, _args, _context, _choice), do: {:error, reason}

  defp dialog_reply(_reply, _request, _args, _context, _choice),
    do: {:error, :invalid_permission_reply}

  defp dialog_note(%{} = verdict, _context),
    do: "Auto-review flagged this (risk: #{verdict.risk_level}): #{verdict.rationale}"

  defp dialog_note(nil, %{hook_ask: reason}) when is_binary(reason),
    do: "A hook asks first: " <> reason

  defp dialog_note(nil, _context), do: nil

  defp options_for(rule, notes?, tool_rule?) do
    always =
      cond do
        tool_rule? ->
          [
            %{
              label: "Remember for this project",
              description: "allow this tool here via ~/.yach/permissions.cedar"
            }
          ]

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
    do: "#{tool} `#{path}`"

  defp action_text(%{resource: %{id: tool}}, args),
    do: "#{tool} `#{clip(JSON.encode!(args))}`"

  defp clip(text, limit \\ 300),
    do: text |> String.replace(~r/\s+/, " ") |> String.slice(0, limit)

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
