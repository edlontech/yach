defmodule Yach.PortableHooks.Model do
  @moduledoc """
  Runs `prompt` and `agent` hook handlers through `Yach.Provider`.

  The prompt gets the hook input in place of `$ARGUMENTS` (or appended).
  A `prompt` handler is one request without tools. An `agent` handler may
  call only the built-in `read` tool, for at most 50 turns, and every read
  passes the session's plugin hooks and permission checks first, without
  portable hooks. Both must answer with a JSON verdict, `{"ok": true}` or
  `{"ok": false, "reason": "..."}`, optionally with `"impossible"`; any
  other answer is an error.

  `"model"` is a Yach model spec (`provider:id`); a bare id takes the
  session model's provider. Without it the session model is used.
  """

  alias Yach.PortableHooks.Handler
  alias Yach.Tool.Entry

  @max_turns 50

  @verdict """
  Reply with only a JSON object and nothing else: {"ok": true} when the condition holds and \
  the action may go ahead, or {"ok": false, "reason": "<why>"} when it does not. Add \
  "impossible": true to a false verdict when the condition can never be satisfied.
  """

  @prompt_system "You evaluate a hook condition for a coding agent session. " <> @verdict

  @agent_system "You verify a hook condition for a coding agent session. Use the read tool " <>
                  "to inspect files and list directories in the project; you cannot change " <>
                  "anything. " <> @verdict

  @doc "Asks the model for a verdict on `payload`."
  @spec run(map(), map(), map()) :: Handler.result()
  def run(%{"type" => type, "prompt" => prompt} = handler, payload, context)
      when is_binary(prompt) do
    with {:ok, model} <- model(handler, context) do
      messages = [Sycophant.Message.user(Handler.arguments(prompt, payload))]
      verdict_for(type, model, messages, context)
    end
  end

  def run(_handler, _payload, _context),
    do: {:error, {:invalid_handler, "prompt must be a string"}}

  defp verdict_for("prompt", model, messages, context) do
    with {:ok, message} <- request(model, @prompt_system, messages, [], context),
         do: verdict(message)
  end

  defp verdict_for("agent", model, messages, context) do
    with {:ok, snapshot} <- Yach.Plugins.snapshot(context.cwd),
         {:ok, read} <- read_entry(),
         do: loop(model, messages, {snapshot, read}, context, 1)
  end

  defp model(%{"model" => model}, context) when is_binary(model) and model != "" do
    cond do
      String.contains?(model, ":") ->
        {:ok, model}

      # NOTE: Claude aliases such as "haiku" are not mapped, write a full id or provider:id.
      match?([_, _], String.split(Map.get(context, :model) || "", ":", parts: 2)) ->
        [provider, _id] = String.split(context.model, ":", parts: 2)
        {:ok, provider <> ":" <> model}

      true ->
        {:error, {:invalid_handler, "model #{model} needs a provider prefix"}}
    end
  end

  defp model(%{"model" => other}, _context),
    do: {:error, {:invalid_handler, "model must be a string, got #{inspect(other)}"}}

  defp model(_handler, %{model: model}) when is_binary(model), do: {:ok, model}
  defp model(_handler, _context), do: {:error, {:invalid_handler, "no model for the hook"}}

  defp request(model, system, messages, tools, context) do
    Yach.Provider.request(model, system, messages, fn _chunk -> :ok end,
      tools: tools,
      session: nil,
      usage: %{kind: :review, session_id: Map.get(context, :session_id), cwd: context.cwd}
    )
  end

  defp read_entry do
    case Yach.Tool.Registry.lookup("read") do
      {:ok, read} -> {:ok, read}
      :error -> {:error, :read_unavailable}
    end
  end

  defp loop(model, messages, {_snapshot, read} = tools, context, turn) do
    case request(model, @agent_system, messages, [read.spec], context) do
      {:ok, %{tool_calls: [_ | _]}} when turn >= @max_turns ->
        {:error, {:too_many_turns, @max_turns}}

      {:ok, %{tool_calls: [_ | _] = calls} = message} ->
        results = Enum.map(calls, &call_result(&1, tools, context))
        loop(model, messages ++ [message | results], tools, context, turn + 1)

      {:ok, message} ->
        verdict(message)

      {:error, _} = error ->
        error
    end
  end

  defp call_result(%{name: "read"} = call, {snapshot, read}, context) do
    id = "hook:agent:" <> Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    context = context |> Map.delete(:portable_hooks) |> Map.put(:tool_call_id, id)
    checked = %{id: id, name: "read", arguments: call.arguments || %{}}

    result =
      case Yach.Hooks.before_tool(snapshot, read, checked, context) do
        {:ok, arguments, _hook_id} -> Entry.call(read, arguments, context)
        {:error, error} -> {:error, Exception.message(error)}
      end

    Sycophant.Message.tool_result(call, result_text(result))
  end

  defp call_result(call, _tools, _context),
    do: Sycophant.Message.tool_result(call, "only read is available")

  defp result_text({:ok, text}), do: text
  defp result_text({:ok, text, _images}), do: text
  defp result_text({:error, reason}) when is_binary(reason), do: reason
  defp result_text({:error, reason}) when is_exception(reason), do: Exception.message(reason)
  defp result_text({:error, reason}), do: inspect(reason)

  defp verdict(%Sycophant.Message{content: content}) do
    text = text_content(content)
    json = text |> String.trim() |> unfence()

    case JSON.decode(json) do
      {:ok, %{"ok" => ok} = verdict} when is_boolean(ok) ->
        check(Map.take(verdict, ["ok", "reason", "impossible"]), text)

      _ ->
        invalid(text)
    end
  end

  defp check(%{"impossible" => impossible}, text) when not is_boolean(impossible),
    do: invalid(text)

  defp check(%{"ok" => true} = verdict, _text), do: {:ok, verdict}

  defp check(%{"ok" => false, "reason" => reason} = verdict, _text)
       when is_binary(reason) and reason != "",
       do: {:ok, verdict}

  defp check(_verdict, text), do: invalid(text)

  defp invalid(text), do: {:error, {:invalid_verdict, String.slice(text, 0, 500)}}

  defp unfence(text) do
    case Regex.run(~r/\A```(?:json)?\s*\n(.*)\n```\z/s, text) do
      [_, inner] -> inner
      nil -> text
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
end
