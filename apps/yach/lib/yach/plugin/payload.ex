defmodule Yach.Plugin.Payload do
  @moduledoc """
  Plain, string-keyed data for hook payloads.

  Host history and tool specs are converted by fixed field extraction so no
  provider or Ecto struct, and nothing plugin-controlled, is fed to a generic
  decoder on either side of the node boundary.
  """

  alias Yach.SDK.Wire

  @doc "One message as plain data."
  @spec message(Sycophant.Message.t()) :: map()
  def message(%Sycophant.Message{} = message) do
    %{
      "role" => Atom.to_string(message.role),
      "content" => message.content,
      "tool_calls" => message.tool_calls && Enum.map(message.tool_calls, &tool_call/1),
      "tool_call_id" => message.tool_call_id
    }
  end

  @doc "Persisted rows as plain messages."
  @spec history([Yach.Store.Message.t()]) :: [map()]
  def history(rows), do: Enum.map(rows, &message(&1.message))

  @doc "The `before_model_request` payload with an empty context list."
  @spec model_payload(String.t() | nil, [Yach.Store.Message.t()], String.t(), [
          Yach.Tool.specification()
        ]) ::
          map()
  def model_payload(system_prompt, rows, model, specs) do
    %{
      "system_prompt" => system_prompt,
      "context" => [],
      "history" => history(rows),
      "model" => model,
      "tools" => Enum.map(specs, &Wire.tool_spec/1)
    }
  end

  @doc "The `before_compact` payload with no replacement summary."
  @spec compact_payload(
          :auto | :manual | :overflow,
          String.t(),
          [Yach.Store.Message.t()],
          String.t() | nil,
          String.t() | nil
        ) :: map()
  def compact_payload(reason, model, rows, first_kept_id, instructions) do
    %{
      "reason" => Atom.to_string(reason),
      "model" => model,
      "history" => history(rows),
      "first_kept_id" => first_kept_id,
      "instructions" => instructions,
      "summary" => nil
    }
  end

  defp tool_call(%Sycophant.ToolCall{id: id, name: name, arguments: arguments}),
    do: %{"id" => id, "name" => name, "arguments" => arguments}
end
