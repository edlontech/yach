defmodule YachTui.ReasoningEffortTest do
  use ExUnit.Case, async: true
  alias ExRatatui.Event.Key
  alias YachTui.Model
  alias YachTui.StatusLine

  test "attach and events track the effort, the status shows it and /new inherits it" do
    {model, _} = Model.new("s", textarea: ExRatatui.textarea_new(), width: 80, height: 24)
    refute Enum.any?(StatusLine.items(model), &String.starts_with?(&1.text, "effort"))

    {model, _} =
      Model.effect_result(model, :attach, %{
        info: %{model: "fake:m", cwd: "/tmp", reasoning_effort: :low},
        status: :idle,
        history: [],
        queue: []
      })

    {model, []} =
      Model.apply_event(model, %Yach.Event{
        session_id: "s",
        type: :effort_changed,
        data: %{effort: :high}
      })

    assert Enum.any?(StatusLine.items(model), &(&1.text == "effort high"))
    ExRatatui.textarea_set_value(model.textarea, "/new")

    assert {:noreply, _, [{:start, opts}]} =
             Model.handle_key(model, %Key{code: "enter", modifiers: []})

    assert opts[:effort] == :high
  end
end
