defmodule Yach.Permissions.TranscriptTest do
  use ExUnit.Case, async: true
  alias Yach.Permissions.Transcript

  test "keeps text from multipart messages but omits reasoning" do
    history = [
      %{
        message:
          Sycophant.Message.assistant([
            %Sycophant.Message.Content.Text{text: "user-visible text"},
            %{type: "thinking", text: "private reasoning"}
          ])
      }
    ]

    text = Transcript.compact(history, %{tool: "bash", arguments: %{}})
    assert text =~ "user-visible text"
    refute text =~ "private reasoning"
  end

  test "bounds history by bytes, keeps newest content, excludes reasoning and appends the action" do
    history =
      for n <- 1..40,
          do: %{
            message: %Sycophant.Message{
              role: :tool_result,
              content: "row#{n}:" <> String.duplicate("é", 5_000),
              metadata: %{"reasoning" => "secret reasoning"}
            }
          }

    text = Transcript.compact(history, %{tool: "bash", arguments: %{"command" => "ls"}})
    assert String.valid?(text)
    assert text =~ "[truncated]"
    assert text =~ "row40:"
    refute text =~ "row1:"
    refute text =~ "secret reasoning"
    [body, action] = String.split(text, "</transcript>")
    assert byte_size(body) < 41_000
    assert action =~ "<action_under_review>"
    assert String.ends_with?(action, "</action_under_review>")
    assert action =~ "ls"
  end
end
