defmodule YachTui.Transcript.FencesTest do
  use ExUnit.Case, async: true

  alias YachTui.Transcript.Fences

  test "splits prose and fenced code, taking the language from the info string" do
    text = "intro\n\n```elixir {:lang}\nx = 1\n\ny = 2\n```\n\noutro"

    assert Fences.split(text) == [
             {:prose, "intro\n"},
             {:code, "elixir", "x = 1\n\ny = 2"},
             {:prose, "\noutro"}
           ]
  end

  test "text without fences is one prose segment, even when empty" do
    assert Fences.split("just **text**") == [{:prose, "just **text**"}]
    assert Fences.split("") == [{:prose, ""}]
  end

  test "a fence closes only on the same character, at least as long, with nothing after it" do
    text = "````md\n```\n~~~\n```` trailing\n````\nafter"

    assert Fences.split(text) == [
             {:code, "md", "```\n~~~\n```` trailing"},
             {:prose, "after"}
           ]
  end

  test "tilde fences, no language, and whitespace-only prose between blocks" do
    assert Fences.split("~~~\na\n~~~\n\n```sh\nb\n```") == [
             {:code, nil, "a"},
             {:code, "sh", "b"}
           ]
  end

  test "an unclosed fence runs to the end, as while streaming" do
    assert Fences.split("look:\n```rust\nfn main") == [
             {:prose, "look:"},
             {:code, "rust", "fn main"}
           ]
  end

  test "fences indented four spaces or with backticks in the info string stay prose" do
    text = "    ```elixir\n    x\n    ```\n``` a`b\nc"
    assert Fences.split(text) == [{:prose, text}]
  end
end
