defmodule Yach.Session.CompactionChatGPTTest do
  use ExUnit.Case, async: true

  alias Sycophant.Message
  alias Yach.Session.Compaction
  alias Yach.Store.Message, as: Row

  test "ChatGPT models use their OpenAI context window for measured compaction" do
    assert {:ok, %{limits: %{context: window}}} = LLMDB.model("openai:gpt-4o-mini")
    threshold = Keyword.get(Application.get_env(:yach, :compaction, []), :threshold, 0.8)
    measured = trunc(window * threshold) + 1

    rows = [
      %Row{
        message: %{
          Message.assistant("reply")
          | metadata: %{"usage" => %{"input_tokens" => measured, "output_tokens" => 0}}
        }
      }
    ]

    assert Compaction.context_size(rows, "chatgpt:gpt-4o-mini") == measured
    assert Compaction.due?(rows, "chatgpt:gpt-4o-mini")
  end
end
