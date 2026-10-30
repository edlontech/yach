defmodule Yach.Tools.AskUserQuestion do
  @moduledoc """
  Asks the user up to four multiple-choice questions through `Yach.UI.select/4`.

  Questions are shown one dialog at a time, in order. A cancelled, timed out
  or unanswerable dialog fails the whole call with an error the model can
  read; earlier answers are dropped. Each dialog waits what is left of the
  call's `deadline_ms`, capped at 5 minutes, so the deadline bounds the sum
  of all answers.
  """
  @behaviour Yach.Tool

  @max_wait 300_000
  @min_wait 1_000

  @impl true
  def spec do
    %Sycophant.Tool{
      name: "ask_user_question",
      description:
        "Ask the user 1-4 multiple-choice questions when the request is underspecified or a " <>
          "decision would change the work. Give 2-4 options per question with a short label and " <>
          "a description of the trade-off; put your recommended option first and append " <>
          "\" (Recommended)\" to its label. The user can always type a custom answer instead. " <>
          "Returns the chosen label(s) per question.",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "questions" => %{
            "type" => "array",
            "minItems" => 1,
            "maxItems" => 4,
            "items" => %{
              "type" => "object",
              "properties" => %{
                "question" => %{"type" => "string", "description" => "The full question"},
                "header" => %{
                  "type" => "string",
                  "maxLength" => 16,
                  "description" => "Short tag shown with the question"
                },
                "options" => %{
                  "type" => "array",
                  "minItems" => 2,
                  "maxItems" => 4,
                  "items" => %{
                    "type" => "object",
                    "properties" => %{
                      "label" => %{"type" => "string", "maxLength" => 60},
                      "description" => %{"type" => "string"}
                    },
                    "required" => ["label", "description"]
                  }
                },
                "multiSelect" => %{
                  "type" => "boolean",
                  "description" => "Allow picking several options"
                }
              },
              "required" => ["question", "header", "options"]
            }
          }
        },
        "required" => ["questions"]
      },
      function: nil,
      strict: false
    }
  end

  @impl true
  def call(%{"questions" => questions}, context) when is_list(questions) do
    with :ok <- validate(questions),
         {:ok, answers} <- ask_all(questions, context) do
      {:ok,
       Enum.map_join(answers, "\n\n", fn {question, labels} ->
         "Q: #{question}\nA: #{Enum.join(labels, ", ")}"
       end)}
    end
  end

  def call(_arguments, _context), do: {:error, "missing questions"}

  defp validate(questions) when length(questions) in 1..4 do
    questions
    |> Enum.with_index(1)
    |> Enum.find_value(:ok, fn {question, index} ->
      case validate_question(question) do
        :ok -> nil
        {:error, reason} -> {:error, "question #{index}: #{reason}"}
      end
    end)
  end

  defp validate(_questions), do: {:error, "questions must have 1 to 4 entries"}

  defp validate_question(question) do
    question = if is_map(question), do: question, else: %{}
    text = question["question"]
    header = question["header"]
    options = question["options"]

    cond do
      not (is_binary(text) and text != "") ->
        {:error, "question must be a non-empty string"}

      not (is_binary(header) and String.length(header) <= 16) ->
        {:error, "header must be a string of at most 16 characters"}

      not (is_list(options) and length(options) in 2..4) ->
        {:error, "options must have 2 to 4 entries"}

      true ->
        validate_options(options)
    end
  end

  defp validate_options(options) do
    case first_invalid_option(options) do
      nil -> duplicate_labels?(options)
      error -> error
    end
  end

  defp first_invalid_option(options) do
    options
    |> Enum.with_index(1)
    |> Enum.find_value(fn {option, index} -> invalid_option(option, index) end)
  end

  defp invalid_option(option, index) do
    option = if is_map(option), do: option, else: %{}
    label = option["label"]

    cond do
      not (is_binary(label) and label != "" and String.length(label) <= 60) ->
        {:error, "option #{index}: label must be a string of 1 to 60 characters"}

      not is_binary(option["description"]) ->
        {:error, "option #{index}: description must be a string"}

      true ->
        nil
    end
  end

  defp duplicate_labels?(options) do
    labels = Enum.map(options, & &1["label"])
    if labels == Enum.uniq(labels), do: :ok, else: {:error, "duplicate option labels"}
  end

  defp ask_all(questions, context) do
    questions
    |> Enum.reduce_while({:ok, []}, fn question, {:ok, acc} ->
      options =
        for o <- question["options"], do: %{label: o["label"], description: o["description"]}

      prompt = "#{question["header"]}: #{question["question"]}"
      multi = question["multiSelect"] == true

      with {:ok, wait} <- wait(context),
           {:ok, labels} <- Yach.UI.select(context, prompt, options, multi: multi, timeout: wait) do
        {:cont, {:ok, [{question["question"], labels} | acc]}}
      else
        {:error, reason} -> {:halt, {:error, explain(reason)}}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp wait(%{deadline_ms: deadline}) when is_integer(deadline) do
    case deadline - System.monotonic_time(:millisecond) do
      left when left > 0 -> {:ok, left |> min(@max_wait) |> max(@min_wait)}
      _passed -> {:error, :timeout}
    end
  end

  defp wait(_context), do: {:ok, @max_wait}

  defp explain(:cancelled), do: "cancelled by user"
  defp explain(:timeout), do: "timed out waiting for the user"
  defp explain(:no_client), do: "no client attached"
  defp explain(:client_lost), do: "client disconnected"
  defp explain(:no_session), do: "no session"
end
