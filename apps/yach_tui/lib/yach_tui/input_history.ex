defmodule YachTui.InputHistory do
  @moduledoc """
  Shell-style recall of submitted input for the prompt box.

  `entries` holds submitted texts newest first, skipping a repeat of the
  newest one. While browsing, `index` points at the entry shown in the input
  and `draft` keeps the unsent text that was there when browsing started, so
  moving past the newest entry gives it back.

  It starts from the prompts persisted in the attached session's history, so
  `/resume` brings them back. Slash commands are never persisted and are only
  kept until the next attach.
  """

  defstruct entries: [], index: nil, draft: ""

  @type t :: %__MODULE__{
          entries: [String.t()],
          index: non_neg_integer() | nil,
          draft: String.t()
        }

  @doc """
  Builds the history from persisted message rows, keeping only prompts the
  user typed: job, agent and team notices and compaction markers carry
  metadata of their own and are left out. A prompt sent with armed skills is
  recorded without its skill blocks.
  """
  @spec from_history([Yach.Store.Message.t()]) :: t()
  def from_history(rows) do
    for row <- rows, text = typed_prompt(row), reduce: %__MODULE__{} do
      history -> push(history, text)
    end
  end

  defp typed_prompt(%{message: %{role: :user, metadata: %{"prompt" => text}}}), do: text

  defp typed_prompt(%{message: %{role: :user, metadata: meta, content: text}})
       when meta == %{} and is_binary(text),
       do: text

  defp typed_prompt(%{message: %{role: :user, metadata: meta, content: [%{text: text} | _]}})
       when meta == %{} and is_binary(text),
       do: text

  defp typed_prompt(_row), do: nil

  @doc "Records submitted `text` and stops browsing. Empty text is not recorded."
  @spec push(t(), String.t()) :: t()
  def push(history, ""), do: reset(history)
  def push(%__MODULE__{entries: [text | _]} = history, text), do: reset(history)
  def push(history, text), do: reset(%{history | entries: [text | history.entries]})

  @doc """
  Steps to the next older entry. `current` is the input text, kept as the
  draft when browsing starts. Returns `:none` when there is nothing older.
  """
  @spec older(t(), String.t()) :: {:ok, t(), String.t()} | :none
  def older(%__MODULE__{index: nil} = history, current), do: step(%{history | draft: current}, 0)
  def older(history, _current), do: step(history, history.index + 1)

  @doc """
  Steps to the next newer entry, or back to the draft from the newest one.
  Returns `:none` when not browsing.
  """
  @spec newer(t()) :: {:ok, t(), String.t()} | :none
  def newer(%__MODULE__{index: nil}), do: :none
  def newer(%__MODULE__{index: 0} = history), do: {:ok, reset(history), history.draft}
  def newer(history), do: step(history, history.index - 1)

  defp step(history, index) do
    case Enum.fetch(history.entries, index) do
      {:ok, text} -> {:ok, %{history | index: index}, text}
      :error -> :none
    end
  end

  defp reset(history), do: %{history | index: nil, draft: ""}
end
