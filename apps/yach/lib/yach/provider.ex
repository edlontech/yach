defmodule Yach.Provider do
  @moduledoc "Sycophant request boundary for streamed session turns."

  @doc """
  Requests a completion, passing every stream chunk to `stream`.

  `opts` must carry `tools:`, the plain specs the session's snapshot exposes;
  only those are advertised to the model.
  """
  @spec request(
          String.t(),
          String.t() | nil,
          [Sycophant.Message.t()],
          (Sycophant.StreamChunk.t() -> any()),
          tools: [Yach.Tool.specification()]
        ) ::
          {:ok, Sycophant.Message.t()} | {:error, Yach.Error.Provider.RequestFailed.t()}
  def request(model, system_prompt, history, stream, opts) do
    messages = maybe_system(system_prompt) ++ history
    tools = opts |> Keyword.fetch!(:tools) |> Enum.map(&to_sycophant/1)
    opts = [tools: tools, stream: stream]

    case Sycophant.generate_text(model, messages, opts) do
      {:ok, response} ->
        assistant = response |> Sycophant.Response.messages() |> List.last()

        metadata =
          Map.merge(assistant.metadata || %{}, %{
            "usage" => usage_map(response.usage),
            "model" => response.model,
            "finish_reason" => to_string(response.finish_reason)
          })

        {:ok, %{assistant | metadata: metadata}}

      {:error, cause} ->
        {:error, %Yach.Error.Provider.RequestFailed{cause: cause}}
    end
  end

  @doc "Converts a plain `Yach.Tool.specification/0` into the provider's tool struct."
  @spec to_sycophant(Yach.Tool.specification()) :: Sycophant.Tool.t()
  def to_sycophant(spec), do: struct(Sycophant.Tool, Map.put(spec, :function, nil))

  defp maybe_system(nil), do: []
  defp maybe_system(prompt), do: [Sycophant.Message.system(prompt)]

  defp usage_map(nil), do: %{}

  defp usage_map(usage) do
    usage
    |> Map.from_struct()
    |> Enum.filter(fn {_key, value} -> is_number(value) end)
    |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
  end
end
