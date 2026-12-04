defmodule YachTui.QuestionTest do
  use ExUnit.Case, async: true

  alias YachTui.Question

  test "a token longer than the panel is split so every part stays visible" do
    token = String.duplicate("0123456789", 10)

    request = %{
      prompt: token,
      options: [%{label: "Approve", description: nil}],
      selected: 0,
      source: "core"
    }

    # A width of 36 leaves 32 columns inside the borders and padding.
    %{text: %{lines: lines}} = Question.widget(request, 36, 20)

    prompt =
      lines
      |> Enum.map(fn line -> Enum.map_join(line.spans, & &1.content) end)
      |> Enum.take_while(&(&1 != ""))
      |> Enum.map(&String.trim_leading(&1, " "))

    assert length(prompt) > 1
    assert Enum.all?(prompt, &(String.length(&1) <= 32))
    assert Enum.join(prompt) == token
  end
end
