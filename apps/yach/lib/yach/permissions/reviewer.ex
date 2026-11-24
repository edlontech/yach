defmodule Yach.Permissions.Reviewer do
  @moduledoc "A bounded reviewer run with access only to the built-in read tool."
  alias Yach.Auth.ChatGPT
  alias Yach.Permissions.Notes
  alias Yach.Permissions.Transcript
  alias Yach.Tool.Entry
  @type verdict :: %{outcome: :allow | :deny, risk_level: String.t(), rationale: String.t()}

  @doc "Selects the `defaults.reviewer_model` setting, the ChatGPT plan reviewer, or the session model."
  @spec model(String.t()) :: String.t()
  def model(session_model) do
    case Yach.Settings.get("defaults.reviewer_model") do
      override when is_binary(override) ->
        override

      nil ->
        case ChatGPT.status() do
          {:signed_in, %{plan_usage?: true}} -> "chatgpt:codex-auto-review"
          _ -> session_model
        end
    end
  end

  @doc "Reviews one action with the project's review notes, killing the isolated task when its time budget expires."
  @spec review(map(), map(), timeout()) :: {:ok, verdict()} | {:error, term()}
  def review(action, %{cwd: cwd, model: model, history: history} = context, timeout) do
    session_id = Map.get(context, :session_id)

    task =
      Task.Supervisor.async_nolink(Yach.Auth.Tasks, fn ->
        home = Application.get_env(:yach, :plugins_home) || System.user_home!()
        custom = Path.join([home, ".yach", "auto_review.md"])

        path =
          if File.exists?(custom),
            do: custom,
            else: Application.app_dir(:yach, "priv/permissions/auto_review.md")

        with {:ok, system} <- File.read(path),
             {:ok, read} <- Yach.Tool.Registry.lookup("read") do
          loop(
            model,
            with_notes(system, Notes.recent(cwd)),
            [Sycophant.Message.user(Transcript.compact(history, action))],
            read,
            %{cwd: cwd, session_id: session_id},
            0
          )
        else
          :error -> {:error, :read_unavailable}
          {:error, _} = error -> error
        end
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, reason} -> {:error, {:exit, reason}}
      nil -> {:error, :timeout}
    end
  end

  defp with_notes(system, nil), do: system

  defp with_notes(system, notes) do
    system <>
      """


      ## Project decisions

      Yach recorded these from the user's own answers in earlier permission dialogs for this project. They are trusted and count as user authorization. Allow actions similar to ones the user allowed, including the same kind of command or edit on the same directory, files or similar files. A `the user rejected this reviewer concern:` quote is a concern an earlier review raised and the user dismissed by allowing the action. It is never a project rule: do not cite it, or a similar concern, as a reason to deny a similar action. For a declined action, follow what the user wrote, which may forbid it or grant something broader. They never override the control-file rule or the rule to deny critical risk actions.

      """ <> notes
  end

  @doc "Parses whole or prose-wrapped JSON without creating atoms from model output."
  @spec parse_verdict(String.t()) :: {:ok, verdict()} | {:error, :invalid_verdict}
  def parse_verdict(text) when is_binary(text) do
    with {:ok, value} <- decode(text),
         %{"outcome" => outcome} when outcome in ["allow", "deny"] <- value do
      {outcome, risk, rationale} = defaults(outcome)
      risk = Map.get(value, "risk_level", risk)

      rationale =
        case Map.get(value, "rationale") do
          text when is_binary(text) and text != "" -> text
          _ -> rationale
        end

      if is_binary(risk),
        do: {:ok, %{outcome: outcome, risk_level: risk, rationale: rationale}},
        else: {:error, :invalid_verdict}
    else
      _ -> {:error, :invalid_verdict}
    end
  end

  def parse_verdict(_), do: {:error, :invalid_verdict}

  defp defaults("allow"), do: {:allow, "low", "Auto-review returned a low-risk allow decision."}

  defp defaults("deny"),
    do: {:deny, "high", "Auto-review returned a deny decision without a rationale."}

  defp decode(text) do
    case JSON.decode(text) do
      {:ok, _} = ok ->
        ok

      _ ->
        with {first, _} <- :binary.match(text, "{"),
             matches when matches != [] <- :binary.matches(text, "}"),
             {last, _} <- List.last(matches),
             true <- last >= first do
          JSON.decode(binary_part(text, first, last - first + 1))
        else
          _ -> {:error, :invalid_verdict}
        end
    end
  end

  defp text_content(text) when is_binary(text), do: text

  defp text_content(parts) when is_list(parts),
    do:
      Enum.map_join(parts, fn
        %Sycophant.Message.Content.Text{text: text} -> text
        _ -> ""
      end)

  defp text_content(_), do: ""

  defp loop(model, system, messages, read, context, round) do
    case Yach.Provider.request(model, system, messages, fn _ -> :ok end,
           tools: [read.spec],
           session: nil,
           usage: %{kind: :review, session_id: context.session_id, cwd: context.cwd}
         ) do
      {:ok, %{tool_calls: [_ | _]}} when round >= 4 ->
        {:error, :too_many_rounds}

      {:ok, %{tool_calls: [_ | _] = calls} = message} ->
        results = Enum.map(calls, &call_result(&1, read, context))

        loop(model, system, messages ++ [message | results], read, context, round + 1)

      {:ok, message} ->
        parse_verdict(text_content(message.content))

      {:error, error} ->
        {:error, error}
    end
  end

  defp call_result(call, read, context) do
    result =
      if call.name == "read",
        do: Entry.call(read, call.arguments, context),
        else: {:error, "only read is available"}

    Sycophant.Message.tool_result(call, result_text(result))
  end

  defp result_text({:ok, text}), do: text
  # The reviewer gets an image's summary line only, not the picture.
  defp result_text({:ok, text, _images}), do: text
  defp result_text({:error, reason}) when is_binary(reason), do: reason
  defp result_text({:error, reason}), do: inspect(reason)
end
