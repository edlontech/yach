defmodule Yach.Session.StatusTest do
  use Yach.DataCase

  alias Yach.Error.Invalid.SessionNotFound
  alias Yach.Session
  alias Yach.Sessions

  setup do
    Mimic.set_mimic_global()
    :ok
  end

  @tag :tmp_dir
  test "broadcasts every state entry during a turn with a tool call", %{tmp_dir: cwd} do
    File.write!(Path.join(cwd, "a.txt"), "a\n")
    call = %Sycophant.ToolCall{id: "c1", name: "read", arguments: %{"path" => "a.txt"}}

    Mimic.expect(Sycophant, :generate_text, 2, fn model, messages, _opts ->
      case List.last(messages).role do
        :user -> response(model, messages, nil, [call])
        :tool_result -> response(model, messages, "done")
      end
    end)

    id = start_session(cwd: cwd)
    assert :ok = Session.prompt(id, "read a.txt")
    assert_receive %Yach.Event{type: :turn_finished}, 1_000

    assert statuses() == [:generating, :running_tools, :generating, :idle]
  end

  test "announces a restarted server to attached clients" do
    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      response(model, messages, "hi")
    end)

    id = start_session()
    assert :ok = Session.prompt(id, "hello")
    assert_receive %Yach.Event{type: :turn_finished}, 1_000
    _ = statuses()

    Process.exit(Yach.Session.Registry.whereis({:server, id}), :kill)

    assert_receive %Yach.Event{
                     type: :session_started,
                     data: %{recovered: true, repaired_orphans: 0}
                   },
                   1_000

    assert_receive %Yach.Event{type: :status_changed, data: %{status: :idle}}
  end

  @tag :tmp_dir
  test "info/1 exposes session metadata", %{tmp_dir: cwd} do
    id = start_session(cwd: cwd)

    assert Session.info(id) == %{
             id: id,
             root_session_id: id,
             team_id: id,
             parent_session_id: nil,
             handle: nil,
             model: "fake:m",
             cwd: cwd,
             permission_mode: :ask,
             reasoning_effort: nil
           }

    assert {:error, %SessionNotFound{}} = Session.info("missing")
  end

  defp statuses do
    receive do
      %Yach.Event{type: :status_changed, data: %{status: status}} -> [status | statuses()]
      %Yach.Event{} -> statuses()
    after
      100 -> []
    end
  end

  defp start_session(opts \\ []) do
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
