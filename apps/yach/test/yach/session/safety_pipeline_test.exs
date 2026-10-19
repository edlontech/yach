defmodule Yach.Session.SafetyPipelineTest do
  @moduledoc """
  Full-pipeline policy tests against the real catalog: a trusted project whose
  `plugins.exs` leaves `safety` at its production default, a test UI client,
  and two sessions in different project scopes.
  """
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Sessions

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    Mimic.set_mimic_global()
    cwd = project(tmp, "safe", "%{plugins: []}")
    test = self()
    handler = "safety-pipeline-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler,
      [[:yach, :hook, :stop], [:yach, :tool_call, :stop]],
      fn event, _measurements, metadata, _ -> send(test, {:telemetry, event, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    %{cwd: cwd}
  end

  test "an approved bash call runs after the confirm", %{cwd: cwd} do
    id = start_session(cwd, bash("echo approved"))
    {:ok, client} = Session.attach_client(id)
    assert :ok = Session.prompt(id, "run")

    assert_receive %Yach.Event{type: :ui_request, data: %{client_id: ^client} = request}, 2_000
    assert request.prompt =~ "echo approved"
    :ok = Session.ui_reply(id, request.request_id, {:ok, ["Allow once"]})

    assert_receive %Yach.Event{type: :tool_call_finished, data: %{result: {:ok, "approved\n"}}},
                   2_000

    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 2_000
    assert_received {:telemetry, [:yach, :hook, :stop], %{plugin_id: "core", hook_id: "safety"}}
    assert_received {:telemetry, [:yach, :tool_call, :stop], %{policy: "allowed"}}
  end

  test "a declined bash call never runs", %{cwd: cwd} do
    id = start_session(cwd, bash("touch marker"))
    {:ok, _client} = Session.attach_client(id)
    assert :ok = Session.prompt(id, "run")

    assert_receive %Yach.Event{type: :ui_request, data: request}, 2_000
    :ok = Session.ui_reply(id, request.request_id, {:ok, ["Deny"]})

    assert_receive %Yach.Event{
                     type: :tool_call_finished,
                     data: %{result: {:error, %Yach.Error.Hook.Denied{hook_id: "safety"}}}
                   },
                   2_000

    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 2_000
    refute File.exists?(Path.join(cwd, "marker"))
    assert_received {:telemetry, [:yach, :tool_call, :stop], %{policy: "denied"}}
  end

  test "cancelling while safety waits on confirm never runs the tool", %{cwd: cwd} do
    id = start_session(cwd, bash("touch marker"))
    {:ok, _client} = Session.attach_client(id)
    assert :ok = Session.prompt(id, "run")

    assert_receive %Yach.Event{type: :ui_request, data: %{request_id: request_id}}, 2_000
    assert :ok = Session.cancel(id)
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :cancelled}}, 2_000
    assert_receive %Yach.Event{type: :ui_request_closed, data: %{request_id: ^request_id}}, 2_000
    assert {:error, :unknown_request} = Session.ui_reply(id, request_id, {:ok, ["Allow once"]})
    refute File.exists?(Path.join(cwd, "marker"))
  end

  test "a failing plugin in one project leaves another project's session alone", %{tmp_dir: tmp} do
    broken = project(tmp, "broken", ~s|%{plugins: [{:missing, path: "/nonexistent"}]}|)
    healthy = project(tmp, "healthy", "%{plugins: [], safety: false}")
    File.write!(Path.join(healthy, "a.txt"), "fine\n")
    read = %Sycophant.ToolCall{id: "r1", name: "read", arguments: %{"path" => "a.txt"}}

    broken_id = start_session(broken, read)
    healthy_id = start_session(healthy, read)
    assert :ok = Session.prompt(broken_id, "read")
    assert :ok = Session.prompt(healthy_id, "read")

    assert_receive %Yach.Event{
                     session_id: ^broken_id,
                     type: :error,
                     data: %{error: %Yach.Error.Plugin.Unavailable{}}
                   },
                   2_000

    assert_receive %Yach.Event{
                     session_id: ^healthy_id,
                     type: :tool_call_finished,
                     data: %{result: {:ok, "fine\n"}}
                   },
                   2_000
  end

  defp project(tmp, name, config) do
    cwd = Path.join(tmp, name)
    File.mkdir_p!(Path.join(cwd, ".yach"))
    File.write!(Path.join(cwd, ".yach/plugins.exs"), config)
    :ok = Yach.ProjectTrust.grant(cwd)
    cwd
  end

  defp bash(command),
    do: %Sycophant.ToolCall{id: "b1", name: "bash", arguments: %{"command" => command}}

  defp start_session(cwd, call) do
    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      case List.last(messages).role do
        :user -> response(model, messages, nil, [call])
        _ -> response(model, messages, "done")
      end
    end)

    {:ok, id} = Sessions.start(model: "fake:m", cwd: cwd)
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
