defmodule YachTui.InputAffordancesTest do
  use ExUnit.Case, async: true

  alias ExRatatui.Event.Key
  alias ExRatatui.Frame
  alias ExRatatui.Widgets.Textarea
  alias YachTui.Model
  alias YachTui.View

  test "the input shows the attached session directory and updates after switching" do
    {model, _} =
      Model.new("session-1", textarea: ExRatatui.textarea_new(), width: 100, height: 30)

    terminal = ExRatatui.init_test_terminal(100, 30)

    Enum.reduce(
      [{"session-1", "/tmp/yach-project"}, {"session-2", "/tmp/another-project"}],
      model,
      fn {id, cwd}, model ->
        {model, [:attach]} = Model.effect_result(model, {:switch, id}, :ok)

        {model, []} =
          Model.effect_result(model, :attach, %{
            info: %{model: "fake:model", cwd: cwd},
            status: :idle,
            history: [],
            queue: []
          })

        widgets = View.render(model, %Frame{width: 100, height: 30})
        :ok = ExRatatui.draw(terminal, widgets)
        {_, area} = Enum.find(widgets, fn {widget, _} -> match?(%Textarea{}, widget) end)

        title_line =
          terminal |> ExRatatui.get_buffer_content() |> String.split("\n") |> Enum.at(area.y)

        assert title_line =~ cwd
        model
      end
    )
  end

  test "the chat caret is visible only when the input receives keys" do
    {model, _} =
      Model.new("session-1", textarea: ExRatatui.textarea_new(), width: 100, height: 30)

    {:noreply, transcript, []} = Model.handle_key(model, %Key{code: "tab"})
    picker = Model.open_picker(model, :sessions, [])

    dialog = %{
      request_id: make_ref(),
      kind: :confirm,
      prompt: "Continue?",
      source: "test"
    }

    for {state, visible?} <- [
          {model, true},
          {transcript, false},
          {%{model | focus: :queue}, false},
          {picker, false},
          {%{model | dialogs: [dialog]}, false}
        ] do
      {input, _} =
        state
        |> View.render(%Frame{width: 100, height: 30})
        |> Enum.find(fn {widget, _} -> match?(%Textarea{}, widget) end)

      assert :reversed in input.cursor_style.modifiers == visible?
    end
  end
end
