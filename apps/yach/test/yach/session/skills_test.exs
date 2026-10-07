defmodule Yach.Session.SkillsTest do
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Sessions

  @moduletag :tmp_dir

  setup %{tmp_dir: cwd} do
    Mimic.set_mimic_global()
    skill_dir = Path.join(cwd, ".yach/skills/demo")
    File.mkdir_p!(skill_dir)
    path = Path.join(skill_dir, "SKILL.md")
    File.write!(path, "---\nname: demo\ndescription: Demo skill\n---\n# Demo\n\nFollow me.\n")
    %{cwd: cwd, skill_path: path}
  end

  test "every request lists the skills found in cwd", %{cwd: cwd, skill_path: path} do
    owner = self()

    Mimic.expect(Sycophant, :generate_text, fn model, messages, _opts ->
      send(owner, {:request, messages})
      response(model, messages, "ok")
    end)

    id = start_session(cwd: cwd)
    assert :ok = Session.prompt(id, "hi")
    assert_receive {:request, [%{role: :system, content: system} | _]}
    assert system =~ "<available_skills>"
    assert system =~ "<name>demo</name>"
    assert system =~ "<location>#{path}</location>"
    assert system =~ "You are Yach"
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
  end

  test "a persisted system prompt stays the base of the listing", %{cwd: cwd} do
    owner = self()

    Mimic.expect(Sycophant, :generate_text, fn model, messages, _opts ->
      send(owner, {:request, messages})
      response(model, messages, "ok")
    end)

    id = start_session(cwd: cwd, system_prompt: "base text")
    assert :ok = Session.prompt(id, "hi")
    assert_receive {:request, [%{role: :system, content: system} | _]}
    assert String.starts_with?(system, "base text\n\n# Skills")
    assert system =~ "<name>demo</name>"
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
  end

  test "reading a listed SKILL.md broadcasts skill_loaded from the model", %{
    cwd: cwd,
    skill_path: path
  } do
    call = %Sycophant.ToolCall{
      id: "read-skill",
      name: "read",
      arguments: %{"path" => ".yach/skills/demo/SKILL.md"}
    }

    expect_read_then_done(call)
    id = start_session(cwd: cwd)
    assert :ok = Session.prompt(id, "use demo")
    assert_receive %Yach.Event{type: :tool_call_finished, data: %{tool_call: ^call}}

    assert_receive %Yach.Event{
      type: :message,
      data: %{message: %{message: %{role: :tool_result}}}
    }

    assert_receive %Yach.Event{
      type: :skill_loaded,
      data: %{name: "demo", path: ^path, source: :model}
    }

    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
  end

  test "reading another file does not broadcast skill_loaded", %{cwd: cwd} do
    File.write!(Path.join(cwd, "a.txt"), "plain\n")
    call = %Sycophant.ToolCall{id: "read-a", name: "read", arguments: %{"path" => "a.txt"}}

    expect_read_then_done(call)
    id = start_session(cwd: cwd)
    assert :ok = Session.prompt(id, "read a")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
    refute_received %Yach.Event{type: :skill_loaded}
  end

  defp expect_read_then_done(call) do
    Mimic.expect(Sycophant, :generate_text, 2, fn model, messages, _opts ->
      if List.last(messages).role == :user,
        do: response(model, messages, nil, [call]),
        else: response(model, messages, "done")
    end)
  end

  defp start_session(opts) do
    {:ok, id} = Sessions.start(Keyword.merge([model: "fake:m"], opts))
    on_exit(fn -> Sessions.stop(id) end)
    Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)
    id
  end

  defp response(model, messages, text, calls \\ []) do
    assistant = %Sycophant.Message{role: :assistant, content: text, tool_calls: calls}

    {:ok,
     %Sycophant.Response{
       model: model,
       text: text,
       tool_calls: calls,
       finish_reason: if(calls == [], do: :stop, else: :tool_use),
       usage: %Sycophant.Usage{input_tokens: 1, output_tokens: 1},
       context: %Sycophant.Context{messages: messages ++ [assistant]}
     }}
  end
end
