defmodule Yach.Session.TeamFlowTest do
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Sessions
  alias Yach.Team

  @moduletag :tmp_dir

  setup %{tmp_dir: cwd} do
    Mimic.set_mimic_global()
    File.mkdir_p!(Path.join(cwd, ".yach/agents"))
    File.write!(Path.join(cwd, ".yach/plugins.exs"), "%{plugins: []}")
    :ok = Yach.ProjectTrust.grant(cwd)

    File.write!(
      Path.join(cwd, ".yach/agents/engineer.md"),
      "---\nname: engineer\ndescription: Builds things\n---\nYou are an engineer.\n"
    )

    :ok
  end

  defp start_root(cwd) do
    {:ok, id} = Sessions.start(model: "fake:m", cwd: cwd)
    on_exit(fn -> Sessions.stop(id) end)
    Session.subscribe(id)
    id
  end

  defp response(model, messages, text) do
    {:ok,
     %Sycophant.Response{
       model: model,
       text: text,
       finish_reason: :stop,
       usage: %Sycophant.Usage{input_tokens: 1, output_tokens: 1},
       context: %Sycophant.Context{messages: messages ++ [Sycophant.Message.assistant(text)]}
     }}
  end

  # A request whose last message is a task starting with "block" waits for
  # `:go` and answers with the rest of the task; other tasks answer "report
  # <task>"; every other request is reported to the test and answered "ok".
  defp stub_model do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      last = List.last(messages)

      case last do
        %{role: :user, content: "block " <> text} ->
          send(owner, {:blocked, self()})

          receive do
            :go -> response(model, messages, text)
          end

        %{role: :user, content: "task " <> text} ->
          response(model, messages, "report " <> text)

        _ ->
          send(owner, {:request, last, messages})
          response(model, messages, "ok")
      end
    end)
  end

  defp agent_notices(id),
    do: Enum.filter(Session.history(id), &match?(%{"agent_result" => _}, &1.message.metadata))

  test "spawns and reports to the parent", %{tmp_dir: cwd} do
    stub_model()
    root = start_root(cwd)

    assert {:ok, "engineer-1"} = Team.spawn(root, "engineer", "block finished the work")
    assert_receive {:blocked, child}
    send(child, :go)

    assert_receive %Yach.Event{type: :turn_started, session_id: ^root}
    assert_receive {:request, %{role: :user, content: content} = notice, _messages}
    assert content == "[engineer-1 finished: done]\nfinished the work"
    assert notice.metadata["agent_result"] == %{"handle" => "engineer-1", "status" => "done"}
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^root}
    assert [_] = agent_notices(root)
  end

  test "wait returns at the first result and the rest reach the parent", %{tmp_dir: cwd} do
    stub_model()
    root = start_root(cwd)

    assert {:ok, "engineer-1"} = Team.spawn(root, "engineer", "block one")
    assert_receive {:blocked, first}
    assert {:ok, "engineer-2"} = Team.spawn(root, "engineer", "block two")
    assert_receive {:blocked, second}

    waiting = Task.async(fn -> Team.wait(root, ["engineer-1", "engineer-2"], 5_000) end)
    team = Yach.Session.Registry.whereis({:team, root})
    wait_until(fn -> map_size(:sys.get_state(team).waiters) == 1 end)
    send(first, :go)

    assert {:ok, [%{handle: "engineer-1", status: :done, text: "one"}, {:running, "engineer-2"}]} =
             Task.await(waiting, 1_000)

    again = Task.async(fn -> Team.wait(root, ["engineer-1", "engineer-2"], 5_000) end)

    assert {:ok, [%{handle: "engineer-1", text: "[already delivered]"}, {:running, "engineer-2"}]} =
             Task.await(again, 1_000)

    refute_receive %Yach.Event{type: :turn_started, session_id: ^root}, 300
    send(second, :go)

    assert_receive %Yach.Event{type: :turn_started, session_id: ^root}
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^root}
    assert [%{message: %{content: "[engineer-2 finished: done]\ntwo"}}] = agent_notices(root)
  end

  test "a steered turn does not notify the parent", %{tmp_dir: cwd} do
    stub_model()
    root = start_root(cwd)

    assert {:ok, "engineer-1"} = Team.spawn(root, "engineer", "task first")
    assert_receive %Yach.Event{type: :turn_started, session_id: ^root}
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^root}
    [%{session_id: child}] = Team.roster(root)
    Session.subscribe(child)

    assert :ok = Session.prompt(child, "task steer")
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^child}
    refute_receive %Yach.Event{type: :turn_started, session_id: ^root}, 300

    assert [%{message: %{content: "[engineer-1 finished: done]\nreport first"}}] =
             agent_notices(root)
  end

  test "reports the task turn's text when a steer is queued behind it", %{tmp_dir: cwd} do
    stub_model()
    Mimic.stub(Yach.Team, :acquire_slot, fn _session_id -> :ok end)
    root = start_root(cwd)

    assert {:ok, "engineer-1"} = Team.spawn(root, "engineer", "block the task text")
    assert_receive {:blocked, blocked}
    [%{session_id: child}] = Team.roster(root)
    assert {:queued, _} = Session.prompt(child, "task steer")
    Session.subscribe(child)
    team = Yach.Session.Registry.whereis({:team, root})
    :ok = :sys.suspend(team)
    send(blocked, :go)
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^child}
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^child}
    :ok = :sys.resume(team)

    assert_receive {:request, %{content: "[engineer-1 finished: done]\n" <> text}, _}
    assert text == "the task text"
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^root}, 2_000
  end

  test "reports the text of a final message that also carries thinking", %{tmp_dir: cwd} do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      case List.last(messages) do
        %{role: :user, content: "think"} ->
          final = %Sycophant.Message{
            role: :assistant,
            content: [
              %Sycophant.Message.Content.Thinking{text: "hmm"},
              %Sycophant.Message.Content.Text{text: "the answer"}
            ]
          }

          {:ok,
           %Sycophant.Response{
             model: model,
             text: "the answer",
             finish_reason: :stop,
             usage: %Sycophant.Usage{input_tokens: 1, output_tokens: 1},
             context: %Sycophant.Context{messages: messages ++ [final]}
           }}

        last ->
          send(owner, {:request, last, messages})
          response(model, messages, "ok")
      end
    end)

    root = start_root(cwd)
    assert {:ok, "engineer-1"} = Team.spawn(root, "engineer", "think")

    assert_receive {:request, %{role: :user, content: content}, _messages}
    assert content == "[engineer-1 finished: done]\nthe answer"
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^root}, 2_000
  end

  test "a failed task without a final message reports an explicit text", %{tmp_dir: cwd} do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      case List.last(messages) do
        %{role: :user, content: "fail"} ->
          {:error, %Sycophant.Error.Provider.RateLimited{}}

        last ->
          send(owner, {:request, last, messages})
          response(model, messages, "ok")
      end
    end)

    root = start_root(cwd)
    assert {:ok, "engineer-1"} = Team.spawn(root, "engineer", "fail")

    assert_receive {:request, %{role: :user, content: content}, _messages}
    assert content == "[engineer-1 finished: failed]\n(no final message; turn ended: error)"
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^root}, 2_000
  end

  test "truncates a long result in the notice", %{tmp_dir: cwd} do
    stub_model()
    root = start_root(cwd)
    long = Enum.map_join(1..2_100, fn n -> "line #{n}\n" end)

    assert {:ok, "engineer-1"} = Team.spawn(root, "engineer", "block " <> long)
    assert_receive {:blocked, child}
    send(child, :go)

    assert_receive {:request, %{content: "[engineer-1 finished: done]\n" <> text}, _}
    assert text =~ "[output truncated: showing last 2000 of 2100 lines]"
    refute text =~ "line 100\n"
    assert String.ends_with?(text, "line 2100\n")
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^root}, 2_000
  end

  test "holds an agent result during compaction", %{tmp_dir: cwd} do
    owner = self()
    read = %Sycophant.ToolCall{id: "r", name: "read", arguments: %{"path" => "a.txt"}}
    File.write!(Path.join(cwd, "a.txt"), "contents\n")

    Mimic.stub(Yach.Session.Compaction, :due?, fn rows, _model ->
      match?(%{message: %{role: :tool_result}}, List.last(rows))
    end)

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      last = List.last(messages)

      cond do
        String.starts_with?(last.content || "", "Write a markdown summary") ->
          send(owner, {:summarizing, self()})
          receive do: (:go -> response(model, messages, "SUMMARY"))

        last.content == "go" ->
          assistant = %Sycophant.Message{role: :assistant, tool_calls: [read]}

          {:ok,
           %Sycophant.Response{
             model: model,
             tool_calls: [read],
             finish_reason: :tool_use,
             usage: %Sycophant.Usage{input_tokens: 1, output_tokens: 1},
             context: %Sycophant.Context{messages: messages ++ [assistant]}
           }}

        last.content == "task work" ->
          response(model, messages, "worked")

        true ->
          send(owner, {:request, last, messages})
          response(model, messages, "ok")
      end
    end)

    root = start_root(cwd)
    assert :ok = Session.prompt(root, "go")
    assert_receive {:summarizing, summarizer}
    assert :compacting = Session.status(root)

    assert {:ok, "engineer-1"} = Team.spawn(root, "engineer", "task work")
    team = Yach.Session.Registry.whereis({:team, root})

    wait_until(fn ->
      :sys.get_state(team).members |> Map.values() |> Enum.all?(&(not &1.awaiting?))
    end)

    send(summarizer, :go)

    assert_receive %Yach.Event{type: :compaction_finished, data: %{outcome: :ok}}
    assert_receive {:request, %{content: "[engineer-1 finished: done]\nworked"}, _}
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^root}, 2_000
  end

  defp wait_until(check, tries \\ 150) do
    cond do
      check.() ->
        :ok

      tries == 0 ->
        flunk("condition never held")

      true ->
        Process.sleep(20)
        wait_until(check, tries - 1)
    end
  end
end
