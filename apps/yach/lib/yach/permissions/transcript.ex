defmodule Yach.Permissions.Transcript do
  @moduledoc """
  Bounds reviewer history, omitting reasoning.

  Each entry starts a line with its role and has its later lines indented, so
  tool output cannot forge a `user:` entry, which the reviewer reads as the
  user's request. The wrapper does not mark the whole transcript untrusted:
  reviewers then discount the user's own words and deny authorized steps.
  """
  alias Yach.Session.History

  @item_limit 2_048
  @evidence_budget 16_384
  @budget 131_072
  @marker "[truncated]"

  @doc "Keeps full typed prompts in order with up to 16 KiB of recent evidence."
  @spec compact([map()], %{tool: String.t(), arguments: map()}) ::
          String.t() | {:error, :instructions_too_large}
  def compact(history, action) do
    {rows, remaining} = Enum.reduce(history, {[], @budget}, &reserve_prompt/2)

    if remaining < 0 do
      {:error, :instructions_too_large}
    else
      {items, _} = Enum.reduce(rows, {[], min(remaining, @evidence_budget)}, &include_row/2)

      "<transcript>\n" <>
        Enum.join(items, "\n") <>
        "\n</transcript>\n<action_under_review>\n" <>
        JSON.encode!(action) <> "\n</action_under_review>"
    end
  end

  # Reserve instructions first, leaving evidence newest-first and unrendered.
  defp reserve_prompt(row, {rows, remaining}) do
    case typed_prompt(row) do
      nil ->
        {[row.message | rows], remaining}

      text ->
        prompt = indent("user: #{text}")
        {[prompt | rows], remaining - byte_size(prompt) - 1}
    end
  end

  defp typed_prompt(%{message: %{role: :user, metadata: meta, content: parts}})
       when meta == %{} and is_list(parts),
       do: text_content(parts)

  defp typed_prompt(row), do: History.typed_prompt(row)

  defp include_row(prompt, {items, remaining}) when is_binary(prompt),
    do: {[prompt | items], remaining}

  defp include_row(_message, {_, 0} = acc), do: acc

  defp include_row(message, acc) do
    message
    |> render()
    |> Enum.reverse()
    |> Enum.reduce_while(acc, fn item, {items, remaining} ->
      cost = byte_size(item) + 1

      if cost <= remaining,
        do: {:cont, {[item | items], remaining - cost}},
        else: {:halt, {items, 0}}
    end)
  end

  defp render(%{role: :user} = notice), do: render(%{notice | role: :tool_result})

  defp render(message) do
    content = text_content(message.content)

    text =
      if message.role in [:assistant, :tool_result] and content != "",
        do: [entry("#{message.role}: #{content}")],
        else: []

    calls =
      for call <- Map.get(message, :tool_calls) || [],
          do: entry("tool_call: #{call.name} #{JSON.encode!(call.arguments)}")

    text ++ calls
  end

  defp entry(text), do: text |> indent() |> truncate()
  defp indent(text), do: String.replace(text, ~r/\R/u, "\n  ")

  defp text_content(text) when is_binary(text), do: text

  defp text_content(parts) when is_list(parts),
    do:
      Enum.map_join(parts, fn
        %Sycophant.Message.Content.Text{text: text} -> text
        _ -> ""
      end)

  defp text_content(_), do: ""

  defp truncate(text) when byte_size(text) <= @item_limit, do: text

  defp truncate(text),
    do: valid_prefix(binary_part(text, 0, @item_limit - byte_size(@marker))) <> @marker

  defp valid_prefix(text) do
    if String.valid?(text),
      do: text,
      else: valid_prefix(binary_part(text, 0, byte_size(text) - 1))
  end
end
