defmodule Yach.MCP.Elicitation do
  @moduledoc """
  Answers a server's elicitation request with `Yach.UI` dialogs.

  Each `Yach.MCP.Server` registers `handle/3` on its client; Anubis runs it in
  a task, so blocking on the user is fine. The request goes to the session of
  the oldest caller in flight on that server. The protocol carries no
  correlation id, so with several callers this is a best guess, flagged in
  the `[:yach, :mcp, :elicitation]` telemetry as `ambiguous`.

  One dialog per schema property, in key order: a boolean is a confirm, an
  enum must match an option (asked twice), an integer or number must parse,
  and an empty answer leaves the field out. An empty required field declines
  the whole request; a cancelled dialog cancels it. Each dialog waits at most
  what is left of the caller's `deadline_ms`, capped at 120 s; once the
  deadline has passed no further dialog is shown.
  """

  alias Yach.MCP.Server

  @max_wait 120_000
  @min_wait 1_000

  @spec handle(GenServer.name(), String.t(), map()) ::
          {:accept, map()} | :decline | :cancel | {:error, String.t()}
  def handle(server, message, schema) do
    case caller(server) do
      :none ->
        emit(:cancel, false, 0)
        :cancel

      {:ok, context, ambiguous?} ->
        properties = schema["properties"] || %{}
        required = schema["required"] || []

        reply =
          properties
          |> Enum.sort()
          |> Enum.reduce_while({:accept, %{}}, fn {key, prop}, {:accept, acc} ->
            case ask(context, prompt(message, key, prop), prop) do
              {:ok, nil} ->
                if key in required, do: {:halt, :decline}, else: {:cont, {:accept, acc}}

              {:ok, value} ->
                {:cont, {:accept, Map.put(acc, key, value)}}

              {:error, :cancelled} ->
                {:halt, :cancel}

              {:error, reason} ->
                {:halt, {:error, "elicitation failed: #{inspect(reason)}"}}
            end
          end)

        emit(outcome(reply), ambiguous?, map_size(properties))
        reply
    end
  end

  defp caller(server) do
    Server.elicit(server)
  catch
    :exit, _reason -> :none
  end

  defp wait(%{deadline_ms: deadline}) when is_integer(deadline) do
    case deadline - System.monotonic_time(:millisecond) do
      left when left > 0 -> {:ok, left |> min(@max_wait) |> max(@min_wait)}
      _passed -> {:error, :timeout}
    end
  end

  defp wait(_context), do: {:ok, @max_wait}

  defp prompt(message, key, prop) do
    title = "#{message}\n#{prop["title"] || key}"
    title = if prop["description"], do: "#{title} (#{prop["description"]})", else: title
    if is_list(prop["enum"]), do: "#{title} [#{Enum.join(prop["enum"], ", ")}]", else: title
  end

  defp ask(context, prompt, prop) do
    with {:ok, wait} <- wait(context) do
      case prop do
        %{"type" => "boolean"} ->
          Yach.UI.confirm(context, prompt, timeout: wait)

        %{"enum" => options} when is_list(options) ->
          with {:ok, answer} <- Yach.UI.input(context, prompt, timeout: wait) do
            if answer in options, do: {:ok, answer}, else: ask_again(context, prompt, options)
          end

        %{"type" => type} when type in ["integer", "number"] ->
          with {:ok, answer} <- Yach.UI.input(context, prompt, timeout: wait),
               do: {:ok, parse(type, answer)}

        _string ->
          with {:ok, answer} <- Yach.UI.input(context, prompt, timeout: wait),
               do: {:ok, if(answer == "", do: nil, else: answer)}
      end
    end
  end

  defp ask_again(context, prompt, options) do
    retry = "#{prompt}\nPlease answer one of: #{Enum.join(options, ", ")}"

    with {:ok, wait} <- wait(context),
         {:ok, answer} <- Yach.UI.input(context, retry, timeout: wait),
         do: {:ok, if(answer in options, do: answer)}
  end

  defp parse("integer", answer) do
    case Integer.parse(answer) do
      {value, ""} -> value
      _invalid -> nil
    end
  end

  defp parse("number", answer) do
    case Float.parse(answer) do
      {value, ""} -> value
      _invalid -> nil
    end
  end

  defp outcome({:accept, _content}), do: :accept
  defp outcome({:error, _reason}), do: :error
  defp outcome(atom), do: atom

  defp emit(outcome, ambiguous?, fields) do
    :telemetry.execute([:yach, :mcp, :elicitation], %{}, %{
      outcome: outcome,
      ambiguous: ambiguous?,
      fields: fields
    })
  end
end
