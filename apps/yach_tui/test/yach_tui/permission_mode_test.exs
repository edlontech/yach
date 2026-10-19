defmodule YachTui.PermissionModeTest do
  use ExUnit.Case, async: true
  alias ExRatatui.Event.Key
  alias YachTui.Model
  alias YachTui.StatusLine

  test "Shift-Tab cycles modes while dialogs retain keyboard focus" do
    {model, _} = Model.new("s", textarea: ExRatatui.textarea_new(), width: 80, height: 24)

    for {current, next} <- [{:ask, :auto}, {:auto, :yolo}, {:yolo, :ask}] do
      assert {:noreply, _, [{:set_mode, ^next}]} =
               Model.handle_key(%{model | permission_mode: current}, %Key{code: "back_tab"})
    end

    dialog = %{request_id: make_ref(), kind: :confirm, prompt: "Continue?", source: "core"}

    assert {:noreply, _, []} =
             Model.handle_key(%{model | dialogs: [dialog]}, %Key{code: "back_tab"})

    {model, []} =
      Model.apply_event(model, %Yach.Event{
        session_id: "s",
        type: :mode_changed,
        data: %{mode: :yolo}
      })

    assert model.permission_mode == :yolo
    {model, []} = Model.effect_result(model, {:set_mode, :auto}, :ok)
    assert model.notice == "mode: auto"
  end

  test "status mode styles and priority" do
    for {mode, color} <- [{:ask, nil}, {:auto, :yellow}, {:yolo, :red}] do
      model = %Model{session_id: "s", model_name: "fake:m", permission_mode: mode}
      item = Enum.find(StatusLine.items(model), &(&1.text == to_string(mode)))
      assert item.priority == 90
      assert item.style.fg == color
      if mode == :ask, do: assert(:dim in item.style.modifiers)
      items = StatusLine.fit(StatusLine.items(model), 15)
      assert Enum.any?(items, &(&1.text == "fake:m"))
      refute Enum.any?(items, &(&1.text == to_string(mode)))
    end
  end

  test "attach restores mode and new sessions inherit it" do
    {model, _} = Model.new("s", textarea: ExRatatui.textarea_new(), width: 80, height: 24)

    {model, _} =
      Model.effect_result(model, :attach, %{
        info: %{model: "fake:m", cwd: "/tmp", permission_mode: :yolo},
        status: :idle,
        history: [],
        queue: []
      })

    assert model.permission_mode == :yolo
    ExRatatui.textarea_set_value(model.textarea, "/new")

    assert {:noreply, _, [{:start, opts}]} =
             Model.handle_key(model, %Key{code: "enter", modifiers: []})

    assert opts[:mode] == :yolo
  end
end
