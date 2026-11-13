defmodule Yach.Session.Compaction do
  @moduledoc "Pure planning, model views and summary messages for context compaction."

  alias Yach.Store.Message

  @type reason :: :auto | :manual | :overflow

  @doc "Replaces the compacted prefix with the latest summary and its verbatim tail."
  @spec model_view([Message.t()]) :: [Message.t()]
  def model_view(rows) do
    case rows
         |> Enum.with_index()
         |> Enum.filter(fn {row, _} -> marker?(row) end)
         |> List.last() do
      nil ->
        rows

      {marker, index} ->
        first_kept_id = marker.message.metadata["compaction"]["first_kept_id"]

        tail =
          if is_nil(first_kept_id) do
            []
          else
            rows
            |> Enum.take(index)
            |> Enum.drop_while(&(&1.id != first_kept_id))
            |> Enum.reject(&marker?/1)
          end

        [marker | tail] ++ Enum.drop(rows, index + 1)
    end
  end

  @doc "Whether the row carries compaction metadata."
  @spec marker?(Message.t()) :: boolean()
  def marker?(%{message: %{metadata: metadata}}),
    do: is_map(metadata) and is_map(metadata["compaction"])

  @doc """
  Builds the user summary message stored as an append-only compaction marker.

  A non-empty `tasks` (the session's `Yach.Todo.render/1`) follows the summary,
  so the model keeps the task list once older `todo` calls leave its view.
  """
  @spec marker(String.t(), reason(), String.t() | nil, non_neg_integer() | nil, String.t()) ::
          Sycophant.Message.t()
  def marker(summary, reason, first_kept_id, tokens_before, tasks \\ "") do
    message =
      Sycophant.Message.user(
        "The conversation before this point was compacted. Summary:\n\n<summary>\n" <>
          summary <> "\n</summary>" <> tasks_block(tasks)
      )

    %{
      message
      | metadata: %{
          "compaction" => %{
            "first_kept_id" => first_kept_id,
            "reason" => Atom.to_string(reason),
            "tokens_before" => tokens_before
          }
        }
    }
  end

  defp tasks_block(""), do: ""

  defp tasks_block(tasks) do
    "\n\nCurrent task list (already includes the changes in the messages that follow):" <>
      "\n<tasks>\n" <> tasks <> "\n</tasks>"
  end

  @image_tokens 1_600

  @doc """
  Estimates tokens from content bytes and JSON-encoded tool arguments. Each
  image part counts #{@image_tokens} tokens, the most providers charge for one.
  """
  @spec estimate(Message.t()) :: non_neg_integer()
  def estimate(%{message: message}) do
    argument_bytes =
      Enum.reduce(message.tool_calls || [], 0, fn call, size ->
        size + byte_size(JSON.encode!(call.arguments))
      end)

    case message.content do
      parts when is_list(parts) ->
        Enum.reduce(parts, div(argument_bytes, 4), fn
          %Sycophant.Message.Content.Image{}, tokens -> tokens + @image_tokens
          %{text: text}, tokens when is_binary(text) -> tokens + div(byte_size(text), 4)
          _part, tokens -> tokens
        end)

      content ->
        div(byte_size(content || "") + argument_bytes, 4)
    end
  end

  @doc "Finds the latest usage after the latest marker and adds subsequent estimates."
  @spec context_size([Message.t()], String.t()) :: non_neg_integer() | nil
  def context_size(rows, model) do
    rows
    |> Enum.reverse()
    |> Enum.reduce_while(0, fn row, size ->
      usage = row.message.metadata["usage"]

      cond do
        marker?(row) ->
          {:halt, nil}

        is_map(usage) and map_size(usage) > 0 ->
          {:halt, {:usage, context_tokens(usage, model) + size}}

        true ->
          {:cont, size + estimate(row)}
      end
    end)
    |> case do
      {:usage, size} -> size
      _ -> nil
    end
  end

  @doc "Normalizes usage, including cache tokens for Anthropic and Amazon Bedrock."
  @spec context_tokens(map(), String.t()) :: non_neg_integer()
  def context_tokens(usage, model),
    do: prompt_tokens(usage, model) + Map.get(usage, "output_tokens", 0)

  @doc """
  Tokens the request sent as prompt. Anthropic and Amazon Bedrock report cache
  reads and writes outside `input_tokens`; other providers count them inside it.
  """
  @spec prompt_tokens(map(), String.t()) :: non_neg_integer()
  def prompt_tokens(usage, model) do
    provider = model |> Yach.Models.catalog_spec() |> String.split(":", parts: 2) |> hd()

    keys =
      if provider in ["anthropic", "amazon_bedrock"] do
        ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]
      else
        ["input_tokens"]
      end

    Enum.sum(Enum.map(keys, &Map.get(usage, &1, 0)))
  end

  @doc "Whether measured context has reached the configured fraction of the model window."
  @spec due?([Message.t()], String.t()) :: boolean()
  def due?(rows, model) do
    with size when is_integer(size) <- context_size(rows, model),
         window when is_integer(window) <- Yach.Models.context_window(model) do
      size >= Yach.Settings.get("compaction.threshold") * window
    else
      _ -> false
    end
  end

  @doc "Finds the earliest safe tail start within the configured token budget."
  @spec plan([Message.t()]) :: {:ok, String.t() | nil} | :noop
  def plan(view) do
    if Enum.all?(view, &marker?/1) do
      :noop
    else
      budget = Yach.Settings.get("compaction.tail_tokens")

      {_, first_kept_id} =
        view
        |> Enum.with_index()
        |> Enum.reverse()
        |> Enum.reduce_while({0, nil}, &tail_step(&1, &2, budget))

      {:ok, first_kept_id}
    end
  end

  @doc "Builds the summary request, truncating only tool result copies on overflow."
  @spec request([Message.t()], reason(), String.t() | nil) ::
          {[Message.t()], Sycophant.Message.t()}
  def request(view, reason, instructions) do
    rows = if reason == :overflow, do: Enum.map(view, &truncate_result/1), else: view

    instruction =
      "Write a markdown summary with these sections: goal and latest user request, decisions and constraints, files touched, current state, next steps. The most recent messages stay visible after the summary. No tools may be called."

    instruction =
      if is_binary(instructions) and instructions != "",
        do: instruction <> "\n\nAdditional instructions: " <> instructions,
        else: instruction

    {rows, Sycophant.Message.user(instruction)}
  end

  @doc "Recognizes context overflow responses without treating other provider errors as overflow."
  @spec overflow?(term()) :: boolean()
  def overflow?(%Yach.Error.Provider.RequestFailed{
        cause: %Sycophant.Error.Provider.BadRequest{body: body}
      })
      when is_binary(body) do
    Regex.match?(
      ~r/context[ _]length|context window|prompt is too long|input is too long|too many tokens|maximum context|maximum number of tokens|request_too_large/i,
      body
    )
  end

  def overflow?(_), do: false

  defp tail_step({row, index}, {size, first_kept_id}, budget) do
    size = size + estimate(row)

    if size > budget do
      {:halt, {size, first_kept_id}}
    else
      cut? =
        index > 0 and
          (row.message.role == :assistant or
             (row.message.role == :user and not marker?(row)))

      {:cont, {size, if(cut?, do: row.id, else: first_kept_id)}}
    end
  end

  defp truncate_result(%{message: %{role: :tool_result, content: content} = message} = row)
       when is_binary(content) do
    if String.length(content) > 2_000 do
      %{
        row
        | message: %{
            message
            | content: String.slice(content, 0, 2_000) <> "\n[truncated for summary]"
          }
      }
    else
      row
    end
  end

  defp truncate_result(row), do: row
end
