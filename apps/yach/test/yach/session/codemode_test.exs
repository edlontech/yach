defmodule Yach.Session.CodemodeTest do
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Sessions

  setup do
    Mimic.set_mimic_global()
    :ok = Yach.Tools.set_codemode(true)
    on_exit(fn -> Yach.Tools.set_codemode(false) end)
    :ok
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

  defp script_turn(code, cwd, opts \\ []) do
    call = %Sycophant.ToolCall{id: "cm-call", name: "codemode", arguments: %{"code" => code}}

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      if List.last(messages).role == :user,
        do: response(model, messages, nil, [call]),
        else: response(model, messages, "done")
    end)

    id = start_session([cwd: cwd] ++ opts)
    assert :ok = Session.prompt(id, "script")
    assert_receive %Yach.Event{type: :tool_call_started, data: %{tool_call: ^call}}
    id
  end

  @tag :tmp_dir
  test "changing the setting changes the tools and guidance on the next request", %{tmp_dir: cwd} do
    Yach.SettingsHelper.put_settings([])
    id = start_session(cwd: cwd)
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model,
                                             [%{role: :system, content: prompt} | _] = msgs,
                                             opts ->
      send(
        owner,
        {:advertised, Enum.any?(opts[:tools], &(&1.name == "codemode")), prompt =~ "# Codemode"}
      )

      response(model, msgs, "done")
    end)

    for {change, enabled?} <- [
          {&Yach.Settings.reset/1, false},
          {&Yach.Settings.cycle/1, true},
          {&Yach.Settings.reset/1, false}
        ] do
      assert :ok = change.("tools.codemode")
      assert :ok = Session.prompt(id, "check tools")
      assert_receive {:advertised, tool?, guidance?}
      assert {tool?, guidance?} == {enabled?, enabled?}
      assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}
    end
  end

  @tag :tmp_dir
  test "nested calls run through the session and only the script output is persisted", %{
    tmp_dir: cwd
  } do
    File.write!(Path.join(cwd, "a.txt"), "a first line\n")

    id =
      script_turn(
        ~S"""
        Tools.call("read", %{"path" => "a.txt"}) |> String.upcase()
        """,
        cwd
      )

    assert_receive %Yach.Event{
      type: :tool_call_started,
      data: %{tool_call: %{id: "cm-call/1", name: "read", arguments: %{"path" => "a.txt"}}}
    }

    assert_receive %Yach.Event{
      type: :tool_call_finished,
      data: %{tool_call: %{id: "cm-call/1"}, result: {:ok, "a first line\n"}}
    }

    assert_receive %Yach.Event{
      type: :tool_call_finished,
      data: %{tool_call: %{id: "cm-call"}, result: {:ok, "=> \"A FIRST LINE\\n\""}}
    }

    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000

    [result] = for %{message: %{role: :tool_result} = m} <- Session.history(id), do: m
    assert result.tool_call_id == "cm-call"

    assert result.metadata["nested_calls"] == [
             %{"id" => "cm-call/1", "tool" => "read", "status" => "ok", "policy" => "allowed"}
           ]
  end

  @tag :tmp_dir
  test "measures nested reply bytes and final output without adding them to the text", %{
    tmp_dir: cwd
  } do
    File.write!(Path.join(cwd, "a"), "éé")
    File.write!(Path.join(cwd, "b"), "abc")
    code = ~S|length(Tools.many([{"read", %{"path" => "a"}}, {"read", %{"path" => "b"}}]))|
    id = script_turn(code, cwd)
    assert_receive %Yach.Event{type: :turn_finished}, 2_000

    [result] = for %{message: %{role: :tool_result} = m} <- Session.history(id), do: m
    assert result.content == "=> 2"
    assert result.metadata["codemode"] == %{"nested_bytes" => 7, "output_bytes" => 4}
  end

  @tag :tmp_dir
  test "a nested call that needs permission asks the user and records the decision", %{
    tmp_dir: cwd
  } do
    File.mkdir_p!(Path.join(cwd, ".yach"))
    File.write!(Path.join(cwd, ".yach/plugins.exs"), "%{plugins: []}")
    :ok = Yach.ProjectTrust.grant(cwd)
    Mimic.stub(Yach.Tools.Bash, :call, fn %{"command" => command}, _ -> {:ok, command} end)

    code = ~S"""
    Tools.call("bash", %{"command" => "echo nested"}) |> String.upcase()
    """

    call = %Sycophant.ToolCall{id: "cm-call", name: "codemode", arguments: %{"code" => code}}

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      if List.last(messages).role == :user,
        do: response(model, messages, nil, [call]),
        else: response(model, messages, "done")
    end)

    id = start_session(cwd: cwd, mode: :ask)
    {:ok, _} = Session.attach_client(id)
    assert :ok = Session.prompt(id, "script")

    assert_receive %Yach.Event{type: :ui_request, data: request}, 2_000
    assert request.prompt =~ "echo nested"
    refute_received %Yach.Event{type: :tool_call_finished, data: %{tool_call: %{id: "cm-call/1"}}}
    :ok = Session.ui_reply(id, request.request_id, {:ok, ["Allow once"]})

    assert_receive %Yach.Event{
                     type: :tool_call_finished,
                     data: %{tool_call: %{id: "cm-call"}, result: {:ok, "=> \"ECHO NESTED\""}}
                   },
                   2_000

    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
    [result] = for %{message: %{role: :tool_result} = m} <- Session.history(id), do: m
    assert [%{"id" => "cm-call/1", "status" => "ok"}] = result.metadata["nested_calls"]
  end

  @tag :tmp_dir
  test "a skill loaded by a nested call broadcasts skill_loaded", %{tmp_dir: cwd} do
    :ok = Yach.ProjectTrust.grant(cwd)
    path = Path.join(cwd, ".yach/skills/demo/SKILL.md")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "---\nname: demo\ndescription: Demo skill\n---\n# Demo\n")

    script_turn(
      ~S"""
      Tools.call("skill", %{"name" => "demo"}) |> String.length()
      """,
      cwd
    )

    assert_receive %Yach.Event{
                     type: :skill_loaded,
                     data: %{name: "demo", path: ^path, source: :model}
                   },
                   2_000

    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
  end

  @tag :tmp_dir
  test "an image opened by a nested read reaches the model after the script's result", %{
    tmp_dir: cwd
  } do
    png = <<137, 80, 78, 71, 13, 10, 26, 10>>
    File.write!(Path.join(cwd, "shot.png"), png)
    code = ~S|Tools.call("read", %{"path" => "shot.png"})|
    call = %Sycophant.ToolCall{id: "cm-call", name: "codemode", arguments: %{"code" => code}}
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      if Enum.all?(messages, &(&1.role != :tool_result)) do
        response(model, messages, nil, [call])
      else
        send(owner, {:followup, messages})
        response(model, messages, "a logo")
      end
    end)

    id = start_session(cwd: cwd)
    assert :ok = Session.prompt(id, "what is in the screenshot?")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 5_000

    data = Base.encode64(png)
    assert_receive {:followup, messages}

    assert [:user, :assistant, :tool_result, :user] =
             messages |> Enum.map(& &1.role) |> Enum.drop_while(&(&1 == :system))

    assert %{
             content: [_, %Sycophant.Message.Content.Image{data: ^data, media_type: "image/png"}],
             metadata: %{"tool_images" => %{"tool_call_id" => "cm-call/1"}}
           } = List.last(messages)
  end

  @tag :tmp_dir
  test "a script cannot start another script", %{tmp_dir: cwd} do
    script_turn(
      ~S"""
      Tools.call("codemode", %{"code" => "1"})
      """,
      cwd
    )

    assert_receive %Yach.Event{
      type: :tool_call_finished,
      data: %{tool_call: %{id: "cm-call"}, result: {:error, error}}
    }

    assert Exception.message(error) =~ "codemode"
    refute_receive %Yach.Event{type: :tool_call_started, data: %{tool_call: %{id: "cm-call/1"}}}
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
  end

  @tag :tmp_dir
  test "cancelling the turn interrupts the script and its nested call", %{tmp_dir: cwd} do
    id =
      script_turn(
        ~S"""
        Tools.call("bash", %{"command" => "sleep 30"})
        """,
        cwd
      )

    assert_receive %Yach.Event{
      type: :tool_call_started,
      data: %{tool_call: %{id: "cm-call/1", name: "bash"}}
    }

    assert :ok = Session.cancel(id)

    assert_receive %Yach.Event{
      type: :tool_call_finished,
      data: %{tool_call: %{id: "cm-call/1"}, result: {:error, %Yach.Error.Tool.Interrupted{}}}
    }

    assert_receive %Yach.Event{
      type: :tool_call_finished,
      data: %{tool_call: %{id: "cm-call"}, result: {:error, %Yach.Error.Tool.Interrupted{}}}
    }

    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :cancelled}}, 1_000
    assert [_] = for(%{message: %{role: :tool_result} = m} <- Session.history(id), do: m)
  end

  @tag :tmp_dir
  test "a script that times out takes its running nested call down with it", %{tmp_dir: cwd} do
    id =
      script_turn(
        ~S"""
        Tools.call("bash", %{"command" => "sleep 30"})
        """,
        cwd,
        tool_timeout: 300
      )

    assert_receive %Yach.Event{
      type: :tool_call_started,
      data: %{tool_call: %{id: "cm-call/1", name: "bash"}}
    }

    assert_receive %Yach.Event{
                     type: :tool_call_finished,
                     data: %{
                       tool_call: %{id: "cm-call"},
                       result: {:error, %Yach.Error.Tool.Timeout{}}
                     }
                   },
                   1_000

    assert_receive %Yach.Event{
      type: :tool_call_finished,
      data: %{tool_call: %{id: "cm-call/1"}, result: {:error, %Yach.Error.Tool.Interrupted{}}}
    }

    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
    assert [_] = for(%{message: %{role: :tool_result} = m} <- Session.history(id), do: m)
  end
end
