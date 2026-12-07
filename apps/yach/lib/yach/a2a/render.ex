defmodule Yach.A2A.Render do
  @moduledoc """
  Turns decoded A2A 1.0 tasks, messages, stream events and agent cards into
  the text the model sees. Pure and deterministic: the same map always renders
  to the same bytes, so results stay stable in the prompt cache.

  A task renders as `task <id> <state>`, `context <id>`, the status message
  text, then each artifact as `[artifact <name>]` followed by its parts. Text
  parts are kept, data parts become compact JSON, and file parts (`raw` or
  `url`) become `[file <filename> <mediaType>]`; a file URL is never shown,
  since it may be signed. The status text and artifacts are capped so the
  whole result fits the tool output limits (`Yach.Tool.Output`), keeping the
  task lines and the note.
  """

  alias Yach.Tool.Output

  @final ~w(TASK_STATE_COMPLETED TASK_STATE_FAILED TASK_STATE_CANCELED TASK_STATE_REJECTED)
  @interrupted ~w(TASK_STATE_INPUT_REQUIRED TASK_STATE_AUTH_REQUIRED)

  @doc "Renders a task; `note:` adds a last line, such as a hint to call `get` later."
  @spec task(map(), keyword()) :: String.t()
  def task(task, opts \\ []) do
    header =
      ["task #{text(task["id"])} #{state(task)}"] ++
        if(task["contextId"], do: ["context #{text(task["contextId"])}"], else: [])

    body =
      if(status = status_text(task), do: [status], else: []) ++
        for artifact <- task["artifacts"] || [] do
          Enum.join(
            ["[artifact #{text(artifact["name"] || artifact["artifactId"])}]" | parts(artifact)],
            "\n"
          )
        end

    note = if note = opts[:note], do: [note], else: []
    {_lines, max_bytes} = Output.limits()
    fixed = Enum.join(header ++ note, "\n")
    budget = max(max_bytes - byte_size(fixed) - 2, 0)
    body = if body == [], do: [], else: [body |> Enum.join("\n") |> cap(budget)]

    Enum.join(header ++ body ++ note, "\n")
  end

  @doc "Renders a message's parts, one per line."
  @spec message(map()) :: String.t()
  def message(message), do: message |> parts() |> Enum.join("\n") |> cap()

  @doc """
  One progress line for a stream event: status updates and artifact updates;
  nil for anything else.
  """
  @spec event(map()) :: String.t() | nil
  def event(%{"statusUpdate" => %{"taskId" => id} = update}) do
    case status_text(update) do
      nil -> "task #{text(id)} #{state(update)}"
      status -> "task #{text(id)} #{state(update)}: #{one_line(status)}"
    end
  end

  def event(%{"artifactUpdate" => %{"artifact" => artifact}}),
    do: "artifact #{one_line(text(artifact["name"] || artifact["artifactId"]))} updated"

  def event(_event), do: nil

  @doc "Renders an agent card: description, capabilities and skills."
  @spec card(map()) :: String.t()
  def card(card) do
    streaming = if get_in(card, ["capabilities", "streaming"]), do: "yes", else: "no"

    skills =
      for skill <- card["skills"] || [] do
        tags =
          if skill["tags"] in [nil, []],
            do: [],
            else: ["  tags: " <> Enum.join(skill["tags"], ", ")]

        examples = for example <- skill["examples"] || [], do: "  example: " <> example

        Enum.join(
          ["- #{skill["id"]} (#{skill["name"]}): #{skill["description"]}" | tags ++ examples],
          "\n"
        )
      end

    Enum.join(
      ["#{card["name"]}: #{card["description"]}", "streaming: #{streaming}", "skills:" | skills],
      "\n"
    )
    |> cap()
  end

  @doc "The task's state, lowercased without the `TASK_STATE_` prefix."
  @spec state(map()) :: String.t()
  def state(task) do
    case get_in(task, ["status", "state"]) do
      "TASK_STATE_" <> state -> String.downcase(state)
      other when is_binary(other) -> String.downcase(other)
      _none -> "unknown"
    end
  end

  @doc "Whether the task reached a final state."
  @spec final?(map()) :: boolean()
  def final?(task), do: get_in(task, ["status", "state"]) in @final

  @doc "Whether the task waits for input or authentication."
  @spec interrupted?(map()) :: boolean()
  def interrupted?(task), do: get_in(task, ["status", "state"]) in @interrupted

  defp status_text(task) do
    case get_in(task, ["status", "message"]) do
      %{} = message -> message |> parts() |> Enum.join("\n") |> blank_nil()
      _none -> nil
    end
  end

  defp blank_nil(""), do: nil
  defp blank_nil(text), do: text

  defp parts(%{"parts" => parts}) when is_list(parts), do: Enum.map(parts, &part/1)
  defp parts(_container), do: []

  defp part(%{"text" => text}) when is_binary(text), do: text
  defp part(%{"data" => data}), do: JSON.encode!(data)

  # A file URL may be signed, so it never reaches the model.
  defp part(part) when is_map_key(part, "raw") or is_map_key(part, "url"),
    do: "[file #{part["filename"] || "?"} #{part["mediaType"] || "?"}]"

  defp part(_part), do: "[unknown part]"

  # Agent-supplied ids and names: text as is, anything else a placeholder.
  defp text(value) when is_binary(value), do: value
  defp text(value) when is_integer(value), do: Integer.to_string(value)
  defp text(_value), do: "?"

  defp one_line(text), do: String.replace(text, ~r/\s*\R\s*/u, " ")

  # `Yach.Tool.Output.tail/1` keeps whole lines, so a single huge line (a big
  # data part) is also cut to `budget` bytes, notice included, at a character
  # boundary.
  @truncated "[output truncated]\n"
  defp cap(text, budget \\ elem(Output.limits(), 1)) do
    text = Output.tail(text)

    cond do
      byte_size(text) <= budget -> text
      budget <= byte_size(@truncated) -> last_bytes(text, budget)
      true -> @truncated <> last_bytes(text, budget - byte_size(@truncated))
    end
  end

  defp last_bytes(text, n) do
    tail = binary_part(text, byte_size(text) - n, n)
    if String.valid?(tail) or n == 0, do: tail, else: last_bytes(text, n - 1)
  end
end
