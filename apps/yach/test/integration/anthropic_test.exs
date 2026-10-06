defmodule Yach.Integration.AnthropicTest do
  use Yach.LiveCase

  @moduletag :integration
  @moduletag skip: System.get_env("ANTHROPIC_API_KEY") in [nil, ""]
  @model "anthropic:claude-haiku-4-5-20251001"

  test "streams a plain assistant reply" do
    {:ok, id} = Yach.Sessions.start(model: @model)
    on_exit(fn -> Yach.Sessions.stop(id) end)
    events = run_turn(id, "Reply with one short greeting.")

    assert hd(events).type == :turn_started
    assert Enum.any?(events, &(&1.type == :text_delta))

    assert Enum.any?(events, fn
             %Yach.Event{type: :message, data: %{message: %{message: %{role: :assistant}}}} ->
               true

             _ ->
               false
           end)

    delta = Enum.find_index(events, &(&1.type == :text_delta))

    assistant =
      Enum.find_index(events, fn
        %Yach.Event{type: :message, data: %{message: %{message: %{role: :assistant}}}} -> true
        _ -> false
      end)

    assert delta < assistant
    assert assistant < length(events) - 1
    assert List.last(events).data.outcome == :completed
  end

  @tag :tmp_dir
  test "calls read and responds with the first word", %{tmp_dir: cwd} do
    File.write!(Path.join(cwd, "notes.txt"), "blue is the first word\n")
    {:ok, id} = Yach.Sessions.start(model: @model, cwd: cwd)
    on_exit(fn -> Yach.Sessions.stop(id) end)

    events =
      run_turn(
        id,
        "Use the read tool to read notes.txt in the current directory, then tell me its first word."
      )

    assert Enum.any?(events, fn
             %Yach.Event{type: :tool_call_started, data: %{tool_call: %{name: "read"}}} -> true
             _ -> false
           end)

    assert Enum.any?(Yach.Session.history(id), &(&1.message.role == :tool_result))
    assert List.last(events).data.outcome == :completed
    final = List.last(Yach.Session.history(id)).message
    assert final.role == :assistant
    assert is_binary(final.content)
    assert final.content =~ "blue"
  end
end
