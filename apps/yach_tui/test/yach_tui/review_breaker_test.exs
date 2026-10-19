defmodule YachTui.ReviewBreakerTest do
  use ExUnit.Case, async: true
  alias YachTui.Model
  alias YachTui.View

  test "a breaker outcome explains why the turn stopped" do
    {model, _} = Model.new("session", textarea: ExRatatui.textarea_new(), width: 100, height: 30)

    {model, _} =
      Model.apply_event(model, %Yach.Event{
        session_id: "session",
        type: :turn_finished,
        data: %{outcome: :review_breaker}
      })

    terminal = ExRatatui.init_test_terminal(100, 30)
    :ok = ExRatatui.draw(terminal, View.render(model, %ExRatatui.Frame{width: 100, height: 30}))
    assert ExRatatui.get_buffer_content(terminal) =~ "stopped: auto-review denied repeatedly"
  end
end
