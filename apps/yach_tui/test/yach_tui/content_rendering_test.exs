defmodule YachTui.ContentRenderingTest do
  use ExUnit.Case, async: true

  alias ExRatatui.Frame
  alias Sycophant.Message
  alias Sycophant.Message.Content.RedactedThinking
  alias Sycophant.Message.Content.Text
  alias Sycophant.Message.Content.Thinking
  alias Sycophant.ToolCall
  alias YachTui.Model
  alias YachTui.View

  test "encrypted reasoning does not prevent tool activity or confirmation dialogs from rendering" do
    {model, _} =
      Model.new("session", textarea: ExRatatui.textarea_new(), width: 100, height: 30)

    call = %ToolCall{id: "call", name: "bash", arguments: %{"command" => "git status"}}

    row = %Yach.Store.Message{
      id: "assistant",
      message: %Message{
        role: :assistant,
        content: [%RedactedThinking{data: "opaque reasoning"}],
        tool_calls: [call]
      }
    }

    {model, _} =
      Model.apply_event(model, %Yach.Event{
        session_id: "session",
        type: :message,
        data: %{message: row}
      })

    {model, _} =
      Model.apply_event(model, %Yach.Event{
        session_id: "session",
        type: :tool_call_started,
        data: %{tool_call: call}
      })

    model = %{model | status: :running_tools, client_id: "client"}
    screen = draw(model)
    assert screen =~ "bash git status"
    assert screen =~ "running tools"
    refute screen =~ "opaque reasoning"

    {model, _} =
      Model.apply_event(model, %Yach.Event{
        session_id: "session",
        type: :ui_request,
        data: %{
          client_id: "client",
          request_id: make_ref(),
          kind: :confirm,
          source: "safety",
          prompt: "Run git status?"
        }
      })

    assert draw(model) =~ "Run git status?"

    {resumed, _} =
      Model.effect_result(model, :attach, %{
        info: %{model: "fake:model", cwd: "/tmp"},
        status: :running_tools,
        history: [row],
        queue: []
      })

    assert draw(resumed) =~ "bash git status"
    refute draw(resumed) =~ "opaque reasoning"
  end

  test "text parts replace streamed text once and remain readable when resumed" do
    {model, _} =
      Model.new("session", textarea: ExRatatui.textarea_new(), width: 100, height: 30)

    row = %Yach.Store.Message{
      id: "assistant",
      message: %Message{
        role: :assistant,
        content: [
          %Thinking{summary: "private summary", signature: "signature"},
          %Text{text: "Project "},
          %RedactedThinking{data: "opaque reasoning"},
          %Text{text: "is healthy."}
        ]
      }
    }

    {model, _} =
      Model.apply_event(%{model | status: :generating}, %Yach.Event{
        session_id: "session",
        type: :text_delta,
        data: %{text: "Project "}
      })

    event = %Yach.Event{session_id: "session", type: :message, data: %{message: row}}
    {model, _} = Model.apply_event(model, event)
    {model, _} = Model.apply_event(model, event)

    {resumed, _} =
      Model.effect_result(model, :attach, %{
        info: %{model: "fake:model", cwd: "/tmp"},
        status: :idle,
        history: [row],
        queue: []
      })

    for displayed <- [model, resumed] do
      screen = draw(displayed)
      assert length(String.split(screen, "Project is healthy.")) == 2
      refute screen =~ "signature"
      refute screen =~ "opaque reasoning"
    end

    assert draw(resumed) =~ "\u25b8 thinking: private summary"
  end

  defp draw(model) do
    terminal = ExRatatui.init_test_terminal(100, 30)
    :ok = ExRatatui.draw(terminal, View.render(model, %Frame{width: 100, height: 30}))
    ExRatatui.get_buffer_content(terminal)
  end
end
