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

  describe "input history" do
    setup do
      {model, _} =
        Model.new("session-1", textarea: ExRatatui.textarea_new(), width: 100, height: 30)

      model =
        Enum.reduce(["first", "/models", "line one\nline two"], model, fn text, model ->
          {model, _} = Model.paste(model, text)
          {:noreply, model, _} = Model.handle_key(model, %Key{code: "enter"})
          model
        end)

      %{model: model}
    end

    test "Up recalls older submissions and Down returns to the draft", %{model: model} do
      {model, _} = Model.paste(model, "draft")

      model = press(model, "up")
      assert value(model) == "line one\nline two"

      model = model |> press("up") |> press("up")
      assert value(model) == "/models"
      assert model.completion == nil

      model = press(model, "up")
      assert value(model) == "first"
      assert value(press(model, "up")) == "first"

      model = model |> press("down") |> press("down")
      assert value(model) == "line one\nline two"

      model = press(model, "down")
      assert value(model) == "draft"
      assert value(press(model, "down")) == "draft"
    end

    test "a recalled entry submits as typed and is not recorded twice", %{model: model} do
      model = model |> press("up") |> press("up") |> press("up") |> press("up")

      assert {:noreply, model, [{:prompt, "first"}]} =
               Model.handle_key(model, %Key{code: "enter"})

      model = press(model, "up")
      assert value(model) == "first"
      assert value(press(model, "up")) == "line one\nline two"
    end
  end

  test "attaching seeds the history with the session's typed prompts" do
    {model, _} =
      Model.new("session-1", textarea: ExRatatui.textarea_new(), width: 100, height: 30)

    user = fn id, text, meta ->
      %Yach.Store.Message{id: id, message: %{Sycophant.Message.user(text) | metadata: meta}}
    end

    history = [
      user.("u1", "fix the bug", %{}),
      user.("u0", [%Sycophant.Message.Content.Text{text: "see shot.png"}], %{}),
      user.("u2", "[job j1 finished: ok]\nout", %{"job" => %{"id" => "j1"}}),
      user.("u3", "<skill name=\"x\">body</skill>\nuse x", %{
        "skills" => ["x"],
        "prompt" => "use x"
      }),
      %Yach.Store.Message{id: "a1", message: Sycophant.Message.assistant("done")}
    ]

    {model, []} =
      Model.effect_result(model, :attach, %{
        info: %{model: "fake:model", cwd: "/tmp"},
        status: :idle,
        history: history,
        queue: []
      })

    model = press(model, "up")
    assert value(model) == "use x"
    model = press(model, "up")
    assert value(model) == "see shot.png"
    model = press(model, "up")
    assert value(model) == "fix the bug"
    assert value(press(model, "up")) == "fix the bug"
  end

  defp press(model, code) do
    {:noreply, model, []} = Model.handle_key(model, %Key{code: code})
    model
  end

  defp value(model), do: ExRatatui.textarea_get_value(model.textarea)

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
