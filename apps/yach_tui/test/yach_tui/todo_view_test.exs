defmodule YachTui.TodoViewTest do
  use ExUnit.Case, async: true

  alias ExRatatui.Style
  alias YachTui.TodoView

  defp spans(line), do: Enum.map(line.spans, &{&1.content, &1.style})

  test "the header dims the label and bolds the counts" do
    assert spans(TodoView.line("tasks 1/7 done")) == [
             {"tasks ", %Style{modifiers: [:dim]}},
             {"1/7", %Style{modifiers: [:bold]}},
             {" done", %Style{modifiers: [:dim]}}
           ]
  end

  test "a finished list shows the counts in green" do
    assert spans(TodoView.line("tasks 3/3 done")) == [
             {"tasks ", %Style{modifiers: [:dim]}},
             {"3/3", %Style{fg: :green, modifiers: [:bold]}},
             {" done", %Style{modifiers: [:dim]}}
           ]
  end

  test "the task in progress is cyan, pending is plain and completed is green" do
    assert spans(TodoView.line("\u25B8 #2 writing tests")) == [
             {"\u25B8", %Style{fg: :cyan, modifiers: [:bold]}},
             {" #2 writing tests", %Style{fg: :cyan, modifiers: [:bold]}}
           ]

    assert spans(TodoView.line("\u25CB #3 format")) == [
             {"\u25CB", %Style{modifiers: [:dim]}},
             {" #3 format", %Style{}}
           ]

    assert spans(TodoView.line("\u2713 #1 read code")) == [
             {"\u2713", %Style{fg: :green}},
             {" #1 read code", %Style{fg: :green}}
           ]
  end

  test "unknown lines and malformed headers stay plain" do
    assert spans(TodoView.line("plugin widget line")) == [{"plugin widget line", %Style{}}]
    assert spans(TodoView.line("tasks odd")) == [{"tasks odd", %Style{modifiers: [:dim]}}]
  end
end
