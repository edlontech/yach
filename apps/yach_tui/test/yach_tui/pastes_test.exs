defmodule YachTui.PastesTest do
  use ExUnit.Case, async: true

  alias ExRatatui.Event.Key
  alias ExRatatui.Layout.Rect
  alias YachTui.Model
  alias YachTui.Pastes

  test "a short single-line paste goes in unchanged" do
    assert Pastes.collapse(%{}, "hello", nil) == {"hello", %{}}
  end

  test "a multi-line or long paste becomes a numbered placeholder with a token estimate" do
    {first, pastes} = Pastes.collapse(%{}, "line one\nline two", nil)
    assert first == "[text #1 (4 tokens)]"

    {second, pastes} = Pastes.collapse(pastes, String.duplicate("a", 4000), nil)
    assert second == "[text #2 (1k tokens)]"

    assert Pastes.expand("see #{first} and #{second}", pastes) ==
             "see line one\nline two and #{String.duplicate("a", 4000)}"
  end

  @tag :tmp_dir
  test "a pasted image path becomes an image placeholder", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "my shot.png"), "png")

    assert {"[image #1]", %{"[image #1]" => "my\\ shot.png"}} =
             Pastes.collapse(%{}, "my\\ shot.png", dir)

    assert {"missing.png", _} = Pastes.collapse(%{}, "missing.png", dir)
  end

  test "cells covers the placeholder as the textarea wraps it" do
    {marker, pastes} = Pastes.collapse(%{}, "a\nb", nil)
    area = %Rect{x: 3, y: 5, width: 12, height: 4}

    # "hi [text #1" then "(1 tokens)]" on the next row.
    assert Pastes.cells("hi " <> marker, pastes, area) == [
             %Rect{x: 6, y: 5, width: 8, height: 1},
             %Rect{x: 3, y: 6, width: 11, height: 1}
           ]

    assert Pastes.cells(String.duplicate("x\n", 5) <> marker, pastes, area) == []
  end

  test "the input sends the pasted text in place of the placeholder" do
    {m, _} = Model.new("s", textarea: ExRatatui.textarea_new(), width: 80, height: 24)
    {m, []} = Model.paste(m, "fix this:\n")
    {m, []} = Model.paste(m, "error one\nerror two")

    assert ExRatatui.textarea_get_value(m.textarea) ==
             "[text #1 (2 tokens)][text #2 (4 tokens)]"

    assert {:noreply, m, [{:prompt, "fix this:\nerror one\nerror two"}]} =
             Model.handle_key(m, %Key{code: "enter", modifiers: []})

    assert m.pastes == %{}
  end
end
