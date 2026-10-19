defmodule Yach.Permissions.Transcript do
  @moduledoc "Bounds reviewer history and marks it as untrusted data, omitting reasoning."
  @item_limit 2_048
  @budget 40_960
  @marker "[truncated]"

  @doc "Keeps the newest text, calls and results within a 40 KB history budget."
  @spec compact([map()], %{tool: String.t(), arguments: map()}) :: String.t()
  def compact(history, action) do
    {items, _} =
      history
      |> Enum.flat_map(fn %{message: message} -> render(message) end)
      |> Enum.reverse()
      |> Enum.reduce_while({[], 0}, fn item, {items, size} ->
        cost = byte_size(item) + 1

        if size + cost <= @budget,
          do: {:cont, {[item | items], size + cost}},
          else: {:halt, {items, size}}
      end)

    "<transcript untrusted=\"true\">\n" <>
      Enum.join(items, "\n") <>
      "\n</transcript>\n<action_under_review>\n" <>
      JSON.encode!(action) <> "\n</action_under_review>"
  end

  defp render(message) do
    content = text_content(message.content)

    text =
      if message.role in [:user, :assistant, :tool_result] and content != "",
        do: [truncate("#{message.role}: #{content}")],
        else: []

    calls =
      for call <- Map.get(message, :tool_calls) || [],
          do: truncate("tool_call: #{call.name} #{JSON.encode!(call.arguments)}")

    text ++ calls
  end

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
