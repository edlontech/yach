defmodule Yach.Plugin.Payload do
  @moduledoc """
  Plain, string-keyed data for hook payloads.

  Host history and tool specs are converted by fixed field extraction so no
  provider or Ecto struct, and nothing plugin-controlled, is fed to a generic
  decoder on either side of the node boundary.
  """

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

  @doc "A tool spec as plain data, `strict` defaulting to false."
  @spec tool_spec(Yach.Tool.specification()) :: map()
  def tool_spec(spec) do
    %{
      "name" => spec.name,
      "description" => spec.description,
      "parameters" => spec.parameters,
      "strict" => Map.get(spec, :strict, false)
    }
  end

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
      "tools" => Enum.map(specs, &tool_spec/1)
    }
  end

  defp tool_call(%Sycophant.ToolCall{id: id, name: name, arguments: arguments}),
    do: %{"id" => id, "name" => name, "arguments" => arguments}
end
