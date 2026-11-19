defmodule Yach.Session.PortableHooksTest do
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Sessions
  alias Yach.Tools.Read

  setup %{tmp_dir: cwd} do
    Mimic.set_mimic_global()
    :ok = Yach.ProjectTrust.grant(cwd)
    File.write!(Path.join(cwd, "a.txt"), "A\n")
    File.write!(Path.join(cwd, "b.txt"), "B\n")
    :ok
  end

  @moduletag :tmp_dir

  test "a PreToolUse hook that exits 2 denies the tool before it runs", %{tmp_dir: cwd} do
    hooks(cwd, %{"PreToolUse" => [command("cat >/dev/null; echo 'no reads today' >&2; exit 2")]})
    script_tool_turn(read("a.txt"))
    Mimic.reject(&Read.call/2)

    id = start_session(cwd)
    assert :ok = Session.prompt(id, "read")

    assert_receive %Yach.Event{
                     type: :tool_call_finished,
                     data: %{result: {:error, %Yach.Error.Hook.Denied{reason: reason}}}
                   },
                   5_000

    assert reason =~ "no reads today"
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 5_000
    [_user, _assistant, result, _final] = Session.history(id)
    assert result.message.metadata["policy"] == "denied"
  end

  test "UserPromptSubmit can block a prompt before it is saved or sent", %{tmp_dir: cwd} do
    hooks(cwd, %{"UserPromptSubmit" => [command("cat >/dev/null; echo 'no secrets' >&2; exit 2")]})

    Mimic.reject(&Sycophant.generate_text/3)

    id = start_session(cwd)
    assert :ok = Session.prompt(id, "the password is hunter2")

    assert_receive %Yach.Event{
                     type: :error,
                     data: %{error: %Yach.Error.Hook.Denied{reason: reason}}
                   },
                   5_000

    assert reason =~ "no secrets"
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :error}}, 5_000
    assert Session.history(id) == []
  end

  test "UserPromptSubmit context follows the prompt into the request", %{tmp_dir: cwd} do
    output =
      JSON.encode!(%{
        "hookSpecificOutput" => %{
          "hookEventName" => "UserPromptSubmit",
          "additionalContext" => "ticket 42"
        }
      })

    hooks(cwd, %{"UserPromptSubmit" => [command("cat >/dev/null; printf '%s' '#{output}'")]})
    owner = self()

    Mimic.expect(Sycophant, :generate_text, fn model, messages, _opts ->
      send(owner, {:sent, Enum.map(messages, &{&1.role, &1.content})})
      response(model, messages, "ok")
    end)

    id = start_session(cwd)
    assert :ok = Session.prompt(id, "fix it")
    assert_receive {:sent, messages}, 5_000
    assert [{:user, "fix it"}, {:user, context}] = Enum.take(messages, -2)
    assert context =~ "ticket 42"
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 5_000
  end

  test "PostToolUse context reaches the model after the tool result", %{tmp_dir: cwd} do
    output =
      JSON.encode!(%{
        "hookSpecificOutput" => %{
          "hookEventName" => "PostToolUse",
          "additionalContext" => "lint clean"
        }
      })

    hooks(cwd, %{"PostToolUse" => [command("cat >/dev/null; printf '%s' '#{output}'")]})
    owner = self()

    Mimic.expect(Sycophant, :generate_text, 2, fn model, messages, _opts ->
      if List.last(messages).role == :user and length(messages) <= 2 do
        response(model, messages, nil, [read("a.txt")])
      else
        send(owner, {:sent, Enum.map(messages, &{&1.role, &1.content})})
        response(model, messages, "done")
      end
    end)

    id = start_session(cwd)
    assert :ok = Session.prompt(id, "read")
    assert_receive {:sent, messages}, 5_000
    assert [{:tool_result, "A\n"}, {:user, context}] = Enum.take(messages, -2)
    assert context =~ "lint clean"
  end

  test "a blocking Stop hook keeps the turn going once, then lets it end", %{tmp_dir: cwd} do
    script =
      "if grep -q 'stop_hook_active\":true'; then exit 0; fi; echo 'run the tests first' >&2; exit 2"

    hooks(cwd, %{"Stop" => [command(script)]})

    Mimic.expect(Sycophant, :generate_text, 2, fn model, messages, _opts ->
      response(model, messages, "done #{length(messages)}")
    end)

    id = start_session(cwd)
    assert :ok = Session.prompt(id, "work")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 5_000

    assert [_prompt, _first, feedback, _second] = Session.history(id)
    assert feedback.message.role == :user
    assert feedback.message.content =~ "run the tests first"
  end

  test "a queued prompt blocked by UserPromptSubmit never joins the running turn", %{tmp_dir: cwd} do
    script = "if grep -q secret; then echo 'no secrets' >&2; exit 2; fi"
    hooks(cwd, %{"UserPromptSubmit" => [command(script)]})
    owner = self()

    Mimic.expect(Sycophant, :generate_text, 2, fn model, messages, _opts ->
      if List.last(messages).role == :user do
        send(owner, {:waiting, self()})
        receive do: (:go -> :ok)
        response(model, messages, nil, [read("a.txt")])
      else
        send(owner, {:sent, Enum.map(messages, & &1.content)})
        response(model, messages, "done")
      end
    end)

    id = start_session(cwd)
    assert :ok = Session.prompt(id, "read a")
    assert_receive {:waiting, request}, 5_000
    assert {:queued, queued} = Session.prompt(id, "the secret is 42")
    send(request, :go)

    assert_receive %Yach.Event{
                     type: :prompt_dequeued,
                     data: %{prompt_id: ^queued, reason: :removed}
                   },
                   5_000

    assert_receive {:sent, contents}, 5_000
    refute Enum.any?(contents, &(is_binary(&1) and &1 =~ "secret"))
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 5_000
  end

  test "continue: false from PostToolUse ends the turn after the tool", %{tmp_dir: cwd} do
    output = JSON.encode!(%{"continue" => false, "stopReason" => "enough for today"})
    hooks(cwd, %{"PostToolUse" => [command("cat >/dev/null; printf '%s' '#{output}'")]})

    Mimic.expect(Sycophant, :generate_text, fn model, messages, _opts ->
      response(model, messages, nil, [read("a.txt")])
    end)

    id = start_session(cwd)
    assert :ok = Session.prompt(id, "read")
    assert_receive %Yach.Event{type: :ui_notify, data: %{text: text}}, 5_000
    assert text =~ "enough for today"
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 5_000
  end

  test "PostModelSwitch hears about a model change", %{tmp_dir: cwd} do
    hooks(cwd, %{"PostModelSwitch" => [command("cat > switched.json")]})
    id = start_session(cwd)
    :ok = Session.set_model(id, "fake:other")
    path = Path.join(cwd, "switched.json")
    assert eventually(fn -> File.exists?(path) and File.read!(path) =~ "fake:other" end)
  end

  describe "with the permission check on" do
    setup %{tmp_dir: cwd} do
      File.mkdir_p!(Path.join(cwd, ".yach"))
      File.write!(Path.join(cwd, ".yach/plugins.exs"), "%{plugins: []}")

      File.write!(
        Path.join(cwd, ".yach/permissions.cedar"),
        ~s|permit(principal, action, resource == Yach::Tool::"bash") when { context has command && context.command like "echo*" };\n| <>
          ~s|forbid(principal, action, resource == Yach::Tool::"bash") when { context has command && context.command like "rm *" };|
      )

      Mimic.stub(Yach.Tools.Bash, :call, fn %{"command" => command}, _ -> {:ok, command} end)
      :ok
    end

    test "a rewritten and allowed input still meets the rules, which see the rewrite", %{
      tmp_dir: cwd
    } do
      output =
        JSON.encode!(%{
          "hookSpecificOutput" => %{
            "hookEventName" => "PreToolUse",
            "permissionDecision" => "allow",
            "updatedInput" => %{"command" => "rm -rf build"}
          }
        })

      hooks(cwd, %{"PreToolUse" => [command("cat >/dev/null; printf '%s' '#{output}'")]})
      script_tool_turn(bash("echo hi"))
      Mimic.reject(&Yach.Tools.Bash.call/2)

      id = start_session(cwd, attach: true)
      assert :ok = Session.prompt(id, "clean")

      assert_receive %Yach.Event{type: :tool_call_finished, data: %{result: {:error, error}}},
                     5_000

      assert Exception.message(error) =~ "denied by permission rule"
      assert_receive %Yach.Event{type: :turn_finished}, 5_000
      refute_received %Yach.Event{type: :ui_request}
    end

    test "an ask from PreToolUse opens the dialog even where a rule allows", %{tmp_dir: cwd} do
      output =
        JSON.encode!(%{
          "hookSpecificOutput" => %{
            "hookEventName" => "PreToolUse",
            "permissionDecision" => "ask",
            "permissionDecisionReason" => "prod shell"
          }
        })

      hooks(cwd, %{"PreToolUse" => [command("cat >/dev/null; printf '%s' '#{output}'")]})
      script_tool_turn(bash("echo hi"))
      Mimic.reject(&Yach.Tools.Bash.call/2)

      id = start_session(cwd, attach: true)
      assert :ok = Session.prompt(id, "say hi")
      assert_receive %Yach.Event{type: :ui_request, data: request}, 5_000
      assert request.prompt =~ "prod shell"
      :ok = Session.ui_reply(id, request.request_id, {:ok, ["Deny"]})

      assert_receive %Yach.Event{
                       type: :tool_call_finished,
                       data: %{result: {:error, %Yach.Error.Hook.Denied{}}}
                     },
                     5_000
    end

    test "PermissionRequest can deny a call before the dialog opens", %{tmp_dir: cwd} do
      hooks(cwd, %{
        "PermissionRequest" => [command("cat >/dev/null; echo 'not on fridays' >&2; exit 2")]
      })

      script_tool_turn(bash("ls"))
      Mimic.reject(&Yach.Tools.Bash.call/2)

      id = start_session(cwd, attach: true)
      assert :ok = Session.prompt(id, "list")

      assert_receive %Yach.Event{type: :tool_call_finished, data: %{result: {:error, error}}},
                     5_000

      assert Exception.message(error) =~ "not on fridays"
      assert_receive %Yach.Event{type: :turn_finished}, 5_000
      refute_received %Yach.Event{type: :ui_request}
    end
  end

  defp eventually(fun, tries \\ 50) do
    cond do
      fun.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(50)
        eventually(fun, tries - 1)
    end
  end

  defp hooks(cwd, events) do
    File.mkdir_p!(Path.join(cwd, ".yach"))
    File.write!(Path.join(cwd, ".yach/hooks.json"), JSON.encode!(%{"hooks" => events}))
  end

  defp command(command, matcher \\ nil) do
    group = %{"hooks" => [%{"type" => "command", "command" => command}]}
    if matcher, do: Map.put(group, "matcher", matcher), else: group
  end

  defp bash(command),
    do: %Sycophant.ToolCall{id: "c1", name: "bash", arguments: %{"command" => command}}

  defp read(path), do: %Sycophant.ToolCall{id: "c1", name: "read", arguments: %{"path" => path}}

  defp script_tool_turn(call) do
    Mimic.expect(Sycophant, :generate_text, 2, fn model, messages, _opts ->
      if List.last(messages).role == :user,
        do: response(model, messages, nil, [call]),
        else: response(model, messages, "done")
    end)
  end

  defp start_session(cwd, opts \\ []) do
    {:ok, id} = Sessions.start(model: "fake:m", cwd: cwd)
    on_exit(fn -> Sessions.stop(id) end)
    Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)
    if opts[:attach], do: {:ok, _} = Session.attach_client(id)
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
