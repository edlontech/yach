defmodule Yach.Session.SkillsTest do
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Sessions

  @moduletag :tmp_dir
  @turn_events [:turn_started, :skill_loaded, :message]

  setup %{tmp_dir: cwd} do
    Mimic.set_mimic_global()
    :ok = Yach.ProjectTrust.grant(cwd)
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

  test "loading a skill with the skill tool broadcasts skill_loaded from the model", %{
    cwd: cwd,
    skill_path: path
  } do
    call = %Sycophant.ToolCall{id: "load-skill", name: "skill", arguments: %{"name" => "demo"}}

    expect_read_then_done(call)
    id = start_session(cwd: cwd)
    assert :ok = Session.prompt(id, "use demo")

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

  test "a blacklisted skill is left out of the system prompt", %{cwd: cwd, skill_path: path} do
    owner = self()
    :ok = Yach.Skills.set_enabled("demo", false)

    Mimic.expect(Sycophant, :generate_text, fn model, messages, _opts ->
      send(owner, {:request, messages})
      response(model, messages, "ok")
    end)

    id = start_session(cwd: cwd)
    assert :ok = Session.prompt(id, "hi")
    assert_receive {:request, [%{role: :system, content: system} | _]}
    refute system =~ "<name>demo</name>"
    refute system =~ path
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
  end

  describe "/skill" do
    test "arms a skill for the next prompt", %{cwd: cwd, skill_path: path} do
      owner = self()

      Mimic.expect(Sycophant, :generate_text, fn model, messages, _opts ->
        send(owner, {:request, messages})
        response(model, messages, "ok")
      end)

      id = start_session(cwd: cwd)
      assert :ok = Session.command(id, "skill", "demo")

      assert_receive %Yach.Event{
        type: :ui_notify,
        data: %{text: "armed skill demo for the next prompt"}
      }

      assert_receive %Yach.Event{type: :command_finished, data: %{name: "skill", result: :ok}}

      assert :ok = Session.prompt(id, "hi")
      assert %Yach.Event{type: :turn_started} = next_event(@turn_events)

      assert %Yach.Event{data: %{name: "demo", path: ^path, source: :user}} =
               next_event([:skill_loaded, :message])

      assert %Yach.Event{data: %{message: %{message: %{role: :user} = user}}} =
               next_event([:skill_loaded, :message])

      assert user.content =~
               "<skill name=\"demo\" path=\"#{path}\">\n# Demo\n\nFollow me.\n</skill>"

      assert String.ends_with?(user.content, "\nhi")
      assert user.metadata == %{"skills" => ["demo"], "prompt" => "hi"}

      assert_receive {:request, messages}
      assert List.last(messages).content == user.content
      assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000

      Mimic.expect(Sycophant, :generate_text, fn model, messages, _opts ->
        response(model, messages, "ok")
      end)

      assert :ok = Session.prompt(id, "again")

      assert_receive %Yach.Event{
        type: :message,
        data: %{message: %{message: %{role: :user} = plain}}
      }

      assert plain.content == "again"
      assert plain.metadata == %{}
      assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
      refute_received %Yach.Event{type: :skill_loaded}
    end

    test "a blacklisted skill cannot be armed", %{cwd: cwd} do
      :ok = Yach.Skills.set_enabled("demo", false)
      id = start_session(cwd: cwd)

      assert :ok = Session.command(id, "skill", "demo")

      assert_receive %Yach.Event{
        type: :command_finished,
        data: %{name: "skill", result: {:error, error}}
      }

      assert Exception.message(error) =~ "skill demo is disabled"
    end

    test "same name replaces, different names accumulate in order", %{cwd: cwd} do
      write_skill(cwd, "other", "# Other\n")

      Mimic.expect(Sycophant, :generate_text, fn model, messages, _opts ->
        response(model, messages, "ok")
      end)

      id = start_session(cwd: cwd)
      for name <- ["demo", "demo", "other"], do: arm(id, name)

      assert :ok = Session.prompt(id, "hi")
      assert_receive %Yach.Event{type: :skill_loaded, data: %{name: "demo"}}
      assert_receive %Yach.Event{type: :skill_loaded, data: %{name: "other"}}
      refute_received %Yach.Event{type: :skill_loaded}

      assert_receive %Yach.Event{
        type: :message,
        data: %{message: %{message: %{role: :user} = user}}
      }

      assert user.metadata["skills"] == ["demo", "other"]
      {demo_at, _} = :binary.match(user.content, "<skill name=\"demo\"")
      {other_at, _} = :binary.match(user.content, "<skill name=\"other\"")
      assert demo_at < other_at
      assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
    end

    test "a skill armed during a turn applies to the queued prompt", %{cwd: cwd} do
      owner = self()

      Mimic.expect(Sycophant, :generate_text, 2, fn model, messages, _opts ->
        if List.last(messages).content == "first" do
          send(owner, {:in_turn, self()})
          receive do: (:go -> :ok)
        end

        response(model, messages, "ok")
      end)

      id = start_session(cwd: cwd)
      assert :ok = Session.prompt(id, "first")
      assert %Yach.Event{type: :turn_started} = next_event(@turn_events)
      assert_receive {:in_turn, request}
      arm(id, "demo")
      assert {:queued, _} = Session.prompt(id, "second")
      refute_received %Yach.Event{type: :skill_loaded}
      send(request, :go)

      assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
      assert %Yach.Event{type: :turn_started} = next_event([:turn_started, :skill_loaded])

      assert %Yach.Event{data: %{name: "demo", source: :user}} =
               next_event([:turn_started, :skill_loaded])

      assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
    end
  end

  describe "load stats" do
    test "the skill tool records a model load", %{cwd: cwd} do
      call = %Sycophant.ToolCall{id: "load-skill", name: "skill", arguments: %{"name" => "demo"}}

      expect_read_then_done(call)
      id = start_session(cwd: cwd)
      assert :ok = Session.prompt(id, "use demo")
      assert_receive %Yach.Event{type: :skill_loaded, data: %{name: "demo"}}

      assert %{"demo" => %{model: 1, user: 0}} = Yach.Skills.load_stats()
      assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
    end

    test "reading a listed SKILL.md records a model load", %{cwd: cwd} do
      call = %Sycophant.ToolCall{
        id: "read-skill",
        name: "read",
        arguments: %{"path" => ".yach/skills/demo/SKILL.md"}
      }

      expect_read_then_done(call)
      id = start_session(cwd: cwd)
      assert :ok = Session.prompt(id, "use demo")
      assert_receive %Yach.Event{type: :skill_loaded, data: %{name: "demo"}}

      assert %{"demo" => %{model: 1, user: 0}} = Yach.Skills.load_stats()
      assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
    end

    test "an armed skill records a user load", %{cwd: cwd} do
      Mimic.expect(Sycophant, :generate_text, fn model, messages, _opts ->
        response(model, messages, "ok")
      end)

      id = start_session(cwd: cwd)
      arm(id, "demo")
      assert :ok = Session.prompt(id, "hi")
      assert_receive %Yach.Event{type: :skill_loaded, data: %{name: "demo", source: :user}}

      assert %{"demo" => %{model: 0, user: 1}} = Yach.Skills.load_stats()
      assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
    end

    test "a rejected skill call records nothing", %{cwd: cwd} do
      call = %Sycophant.ToolCall{id: "load-x", name: "skill", arguments: %{"name" => "missing"}}

      expect_read_then_done(call)
      id = start_session(cwd: cwd)
      assert :ok = Session.prompt(id, "use missing")
      assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000

      assert Yach.Skills.load_stats() == %{}
    end
  end

  defp next_event(types) do
    receive do
      %Yach.Event{type: type} = event ->
        if type in types, do: event, else: next_event(types)
    after
      1_000 -> flunk("no event of type #{inspect(types)}")
    end
  end

  defp arm(id, name) do
    assert :ok = Session.command(id, "skill", name)
    assert_receive %Yach.Event{type: :command_finished, data: %{name: "skill", result: :ok}}
  end

  defp write_skill(cwd, name, body) do
    dir = Path.join(cwd, ".yach/skills/#{name}")
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "SKILL.md"),
      "---\nname: #{name}\ndescription: #{name}\n---\n#{body}"
    )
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
