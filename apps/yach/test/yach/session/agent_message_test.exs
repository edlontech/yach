defmodule Yach.Session.AgentMessageTest do
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Sessions

  @moduletag :tmp_dir

  setup %{tmp_dir: cwd} do
    Mimic.set_mimic_global()
    File.mkdir_p!(Path.join(cwd, ".yach"))
    File.write!(Path.join(cwd, ".yach/plugins.exs"), "%{plugins: []}")
    :ok = Yach.ProjectTrust.grant(cwd)
    {:ok, id} = Sessions.start(model: "fake:m", cwd: cwd)
    on_exit(fn -> Sessions.stop(id) end)
    Session.subscribe(id)
    %{id: id, server: Yach.Session.Registry.whereis({:server, id})}
  end

  defp response(model, messages, calls \\ []) do
    assistant = %Sycophant.Message{role: :assistant, content: "ok", tool_calls: calls}

    {:ok,
     %Sycophant.Response{
       model: model,
       text: "ok",
       tool_calls: calls,
       finish_reason: if(calls == [], do: :stop, else: :tool_use),
       usage: %Sycophant.Usage{input_tokens: 1, output_tokens: 1},
       context: %Sycophant.Context{messages: messages ++ [assistant]}
     }}
  end

  defp stub_model do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      send(owner, {:request, messages})
      response(model, messages)
    end)
  end

  defp deliver(server, wake, text \\ "hi") do
    send(server, {:agent, :message, %{from: "engineer-1", text: text, hop: 1, wake: wake}})
  end

  defp notices(id) do
    Session.history(id)
    |> Enum.filter(&match?(%{"agent_message" => _}, &1.message.metadata))
  end

  defp last_user(messages, n),
    do: for(%{role: :user, content: text} <- messages, do: text) |> Enum.take(-n)

  test "a post does not wake an idle session", %{id: id, server: server} do
    stub_model()
    deliver(server, false)

    refute_receive %Yach.Event{type: :turn_started, session_id: ^id}, 300
    assert notices(id) == []
    assert :ok = Session.prompt(id, "next")
    assert_receive {:request, messages}
    assert Enum.any?(messages, &(&1.content == "[team post from engineer-1]\nhi"))
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^id}
    assert [row] = notices(id)

    assert row.message.metadata == %{
             "agent_message" => %{"from" => "engineer-1", "hop" => 1, "channel" => true}
           }
  end

  test "held posts precede the prompt that starts a turn", %{id: id, server: server} do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      send(owner, {:request, messages})

      if Enum.any?(messages, &(&1.content == "block")) and
           not Enum.any?(messages, &(&1.role == :assistant)) do
        send(owner, {:blocked, self()})
        receive do: (:go -> :ok)
      end

      response(model, messages)
    end)

    deliver(server, false, "idle post")
    assert :ok = Session.prompt(id, "block")
    assert_receive {:request, messages}
    assert ["[team post from engineer-1]\nidle post", "block"] = last_user(messages, 2)

    assert_receive {:blocked, request}
    deliver(server, false, "busy post")
    assert {:queued, _} = Session.prompt(id, "queued")
    send(request, :go)
    assert_receive {:request, messages}
    assert ["[team post from engineer-1]\nbusy post", "queued"] = last_user(messages, 2)
    for _turn <- 1..2, do: assert_receive(%Yach.Event{type: :turn_finished, session_id: ^id})
  end

  test "a post during the last request waits for the next turn", %{id: id, server: server} do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      if List.last(messages).content == "block" do
        send(owner, {:blocked, self()})
        receive do: (:go -> :ok)
      end

      send(owner, {:request, messages})
      response(model, messages)
    end)

    assert :ok = Session.prompt(id, "block")
    assert_receive %Yach.Event{type: :turn_started, session_id: ^id}
    assert_receive {:blocked, request}
    deliver(server, false)
    assert :generating = Session.status(id)
    send(request, :go)
    assert_receive {:request, _}
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^id}
    refute_receive %Yach.Event{type: :turn_started, session_id: ^id}, 300
    assert notices(id) == []

    assert :ok = Session.prompt(id, "next")
    assert_receive {:request, messages}
    assert Enum.any?(messages, &(&1.content == "[team post from engineer-1]\nhi"))
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^id}
    assert [_] = notices(id)
  end

  for wakes <- [[false, true], [true, false]] do
    @tag wakes: wakes
    test "busy notices start one runtime turn in arrival order #{inspect(wakes)}", %{
      id: id,
      server: server,
      wakes: wakes
    } do
      owner = self()

      Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
        if List.last(messages).content == "block" do
          send(owner, {:blocked, self()})
          receive do: (:go -> :ok)
        end

        send(owner, {:request, messages})
        response(model, messages)
      end)

      assert :ok = Session.prompt(id, "block")
      assert_receive %Yach.Event{type: :turn_started, session_id: ^id}
      assert_receive {:blocked, request}
      [first, second] = wakes
      deliver(server, first, "first")
      deliver(server, second, "second")
      assert :generating = Session.status(id)
      send(request, :go)
      assert_receive {:request, _}
      assert_receive %Yach.Event{type: :turn_finished, session_id: ^id}
      assert_receive %Yach.Event{type: :turn_started, session_id: ^id}
      assert_receive {:request, messages}
      assert [one, two] = Enum.take(messages, -2)
      assert String.ends_with?(one.content, "\nfirst")
      assert String.ends_with?(two.content, "\nsecond")
      assert one.metadata["agent_message"]["channel"] == not first
      assert two.metadata["agent_message"]["channel"] == not second
      assert_receive %Yach.Event{type: :turn_finished, session_id: ^id}
      refute_receive %Yach.Event{type: :turn_started, session_id: ^id}, 300
      assert Enum.map(notices(id), & &1.message.content) == [one.content, two.content]
    end
  end

  for wake <- [false, true] do
    @tag wake: wake
    test "a message during running_tools joins the same turn with wake #{wake}", %{
      id: id,
      server: server,
      tmp_dir: cwd,
      wake: wake
    } do
      owner = self()
      release = Path.join(cwd, "release")

      call = %Sycophant.ToolCall{
        id: "blocked",
        name: "bash",
        arguments: %{"command" => "while [ ! -f release ]; do sleep 0.02; done"}
      }

      Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
        send(owner, {:request, messages})
        calls = if List.last(messages).content == "go", do: [call], else: []
        response(model, messages, calls)
      end)

      assert :ok = Session.prompt(id, "go")
      assert_receive %Yach.Event{type: :turn_started, session_id: ^id, data: %{turn_id: turn}}
      assert_receive {:request, _}
      assert_receive %Yach.Event{type: :tool_call_started, session_id: ^id}
      assert :running_tools = Session.status(id)
      deliver(server, wake)
      assert :running_tools = Session.status(id)
      File.write!(release, "go")

      assert_receive {:request, messages}
      assert %{role: :user, metadata: %{"agent_message" => meta}} = List.last(messages)
      assert meta == %{"from" => "engineer-1", "hop" => 1, "channel" => not wake}
      assert Enum.any?(messages, &(&1.role == :tool_result and &1.tool_call_id == "blocked"))
      assert_receive %Yach.Event{type: :turn_finished, session_id: ^id, data: %{turn_id: ^turn}}
      assert [row] = notices(id)
      assert row.message == List.last(messages)
      refute_receive %Yach.Event{type: :turn_started, session_id: ^id}, 300
    end
  end

  test "a direct message wakes an idle session", %{id: id, server: server} do
    stub_model()
    deliver(server, true)

    assert_receive %Yach.Event{type: :turn_started, session_id: ^id}
    assert_receive {:request, messages}
    assert %{role: :user, content: "[message from engineer-1]\nhi"} = List.last(messages)
    assert_receive %Yach.Event{type: :turn_finished, session_id: ^id}
    assert [row] = notices(id)

    assert row.message.metadata == %{
             "agent_message" => %{"from" => "engineer-1", "hop" => 1, "channel" => false}
           }
  end
end
