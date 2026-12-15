defmodule Yach.Session.TurnTest do
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Sessions

  setup do
    Mimic.set_mimic_global()
    :ok
  end

  test "a streamed prompt persists user and assistant messages in event order" do
    Mimic.expect(Sycophant, :generate_text, fn model, messages, opts ->
      for part <- ["hello", " world"] do
        opts[:stream].(%Sycophant.StreamChunk{type: :text_delta, data: part})
      end

      opts[:stream].(%Sycophant.StreamChunk{type: :done})
      response(model, messages, "hello world")
    end)

    id = start_session()
    assert :ok = Session.prompt(id, "hi")
    assert_receive %Yach.Event{type: :turn_started, data: %{turn_id: _}}

    assert_receive %Yach.Event{
      type: :message,
      data: %{message: %{message: %{role: :user, content: "hi"}}}
    }

    assert_receive %Yach.Event{type: :text_delta, data: %{text: "hello"}}
    assert_receive %Yach.Event{type: :text_delta, data: %{text: " world"}}

    assert_receive %Yach.Event{
      type: :message,
      data: %{message: %{message: %{role: :assistant, content: "hello world"}}}
    }

    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
    assert :idle = Session.status(id)
    assert length(Session.history(id)) == 2
    assert List.last(Session.history(id)).message.metadata["usage"]["input_tokens"] == 1
  end

  @tag :tmp_dir
  test "an image file named in the prompt reaches the model and the history as a picture", %{
    tmp_dir: cwd
  } do
    png = <<137, 80, 78, 71, 13, 10, 26, 10>>
    File.write!(Path.join(cwd, "shot.png"), png)
    owner = self()

    Mimic.expect(Sycophant, :generate_text, fn model, messages, _opts ->
      send(owner, {:request, List.last(messages)})
      response(model, messages, "looks fine")
    end)

    id = start_session(cwd: cwd)
    assert :ok = Session.prompt(id, "check shot.png please")
    assert_receive %Yach.Event{type: :turn_finished}, 1_000

    data = Base.encode64(png)

    assert_receive {:request,
                    %{
                      role: :user,
                      content: [
                        %Sycophant.Message.Content.Text{text: "check shot.png please"},
                        %Sycophant.Message.Content.Image{data: ^data, media_type: "image/png"}
                      ]
                    }}

    assert [%{message: %{content: [_text, %Sycophant.Message.Content.Image{data: ^data}]}} | _] =
             Session.history(id)
  end

  @tag :tmp_dir
  test "executes read through the registry and feeds its result into the next model request", %{
    tmp_dir: cwd
  } do
    File.write!(Path.join(cwd, "a.txt"), "a first line\n")
    call = %Sycophant.ToolCall{id: "read-call", name: "read", arguments: %{"path" => "a.txt"}}
    owner = self()

    Mimic.expect(Sycophant, :generate_text, 2, fn model, messages, _opts ->
      case List.last(messages).role do
        :user ->
          response(model, messages, nil, [call])

        :tool_result ->
          send(owner, {:followup, messages})
          response(model, messages, "done")
      end
    end)

    id = start_session(cwd: cwd)
    assert :ok = Session.prompt(id, "read a.txt")
    assert_receive %Yach.Event{type: :tool_call_started, data: %{tool_call: ^call}}

    assert_receive %Yach.Event{
      type: :tool_call_finished,
      data: %{result: {:ok, "a first line\n"}}
    }

    assert_receive %Yach.Event{
      type: :message,
      data: %{message: %{message: %{role: :tool_result, content: "a first line\n"} = result}}
    }

    assert result.metadata["status"] == "ok"
    assert_receive {:followup, messages}
    assert List.last(messages).role == :tool_result

    assert_receive %Yach.Event{
      type: :message,
      data: %{message: %{message: %{role: :assistant, content: "done"}}}
    }

    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
  end

  @tag :tmp_dir
  test "an image opened by read reaches the model after all of the turn's tool results", %{
    tmp_dir: cwd
  } do
    png = <<137, 80, 78, 71, 13, 10, 26, 10>>
    File.write!(Path.join(cwd, "shot.png"), png)
    File.write!(Path.join(cwd, "a.txt"), "text\n")
    image_call = %Sycophant.ToolCall{id: "img", name: "read", arguments: %{"path" => "shot.png"}}
    text_call = %Sycophant.ToolCall{id: "txt", name: "read", arguments: %{"path" => "a.txt"}}
    owner = self()

    Mimic.expect(Sycophant, :generate_text, 2, fn model, messages, _opts ->
      if Enum.all?(messages, &(&1.role != :tool_result)) do
        response(model, messages, nil, [image_call, text_call])
      else
        send(owner, {:followup, messages})
        response(model, messages, "a logo")
      end
    end)

    id = start_session(cwd: cwd)
    assert :ok = Session.prompt(id, "what is in the screenshot?")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000

    data = Base.encode64(png)
    assert_receive {:followup, messages}

    assert [:user, :assistant, :tool_result, :tool_result, :user] =
             messages |> Enum.map(& &1.role) |> Enum.drop_while(&(&1 == :system))

    assert %{
             content: [
               %Sycophant.Message.Content.Text{text: "[image from read: " <> _},
               %Sycophant.Message.Content.Image{data: ^data, media_type: "image/png"}
             ],
             metadata: %{"tool_images" => %{"tool_call_id" => "img"}}
           } = List.last(messages)

    assert [_, _, _, _, %{message: %{metadata: %{"tool_images" => _}}}, _] = Session.history(id)
  end

  test "an unknown tool becomes an error result and the turn completes" do
    call = %Sycophant.ToolCall{id: "missing-call", name: "nope", arguments: %{}}

    Mimic.expect(Sycophant, :generate_text, 2, fn model, messages, _opts ->
      if List.last(messages).role == :user,
        do: response(model, messages, nil, [call]),
        else: response(model, messages, "ok")
    end)

    id = start_session()
    assert :ok = Session.prompt(id, "use nope")

    assert_receive %Yach.Event{
      type: :tool_call_finished,
      data: %{result: {:error, %Yach.Error.Tool.UnknownTool{}}}
    }

    assert_receive %Yach.Event{
      type: :message,
      data: %{message: %{message: %{role: :tool_result} = result}}
    }

    assert result.metadata["status"] == "error"
    assert result.content =~ "nope"
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
  end

  @tag :tmp_dir
  test "a timed out tool returns a failed result without stopping the turn", %{tmp_dir: cwd} do
    call = %Sycophant.ToolCall{
      id: "slow-call",
      name: "bash",
      arguments: %{"command" => "sleep 30"}
    }

    Mimic.expect(Sycophant, :generate_text, 2, fn model, messages, _opts ->
      if List.last(messages).role == :user,
        do: response(model, messages, nil, [call]),
        else: response(model, messages, "recovered")
    end)

    id = start_session(cwd: cwd, tool_timeout: 200)
    assert :ok = Session.prompt(id, "wait")
    assert_receive %Yach.Event{type: :tool_call_started}

    assert_receive %Yach.Event{
                     type: :tool_call_finished,
                     data: %{result: {:error, %Yach.Error.Tool.Timeout{timeout: 200}}}
                   },
                   1_000

    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
    assert Session.status(id) == :idle
  end

  @tag :tmp_dir
  test "a bash timeout_s extends the tool deadline", %{tmp_dir: cwd} do
    call = %Sycophant.ToolCall{
      id: "long-call",
      name: "bash",
      arguments: %{"command" => "sleep 0.5; echo done", "timeout_s" => 5}
    }

    Mimic.expect(Sycophant, :generate_text, 2, fn model, messages, _opts ->
      if List.last(messages).role == :user,
        do: response(model, messages, nil, [call]),
        else: response(model, messages, "finished")
    end)

    id = start_session(cwd: cwd, tool_timeout: 200)
    assert :ok = Session.prompt(id, "wait")

    assert_receive %Yach.Event{
                     type: :tool_call_finished,
                     data: %{result: {:ok, "done\n"}}
                   },
                   2_000

    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
  end

  @tag :tmp_dir
  test "a killed tool task becomes a failed result and a later prompt still works", %{
    tmp_dir: cwd
  } do
    call = %Sycophant.ToolCall{
      id: "kill-call",
      name: "bash",
      arguments: %{"command" => "sleep 30"}
    }

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      case List.last(messages) do
        %Sycophant.Message{role: :user, content: "run slow"} ->
          response(model, messages, nil, [call])

        _ ->
          response(model, messages, "ok")
      end
    end)

    id = start_session(cwd: cwd)
    assert :ok = Session.prompt(id, "run slow")
    assert_receive %Yach.Event{type: :tool_call_started}
    [pid] = Task.Supervisor.children(Yach.Session.Registry.whereis({:tasks, id}))
    Process.exit(pid, :kill)

    assert_receive %Yach.Event{
                     type: :tool_call_finished,
                     data: %{result: {:error, %Yach.Error.Tool.Crashed{}}}
                   },
                   1_000

    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
    assert :ok = Session.prompt(id, "again")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
  end

  test "a busy turn rejects another prompt and can be cancelled while generating" do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, opts ->
      if List.last(messages).content == "wait" do
        send(owner, {:blocked, self()})

        receive do
          :go -> opts[:stream].(%Sycophant.StreamChunk{type: :text_delta, data: "late"})
        end
      end

      response(model, messages, "ready")
    end)

    id = start_session()
    assert :ok = Session.prompt(id, "wait")
    assert_receive {:blocked, worker}
    assert :generating = Session.status(id)
    assert {:queued, queued_id} = Session.prompt(id, "too soon")
    assert :ok = Session.dequeue(id, queued_id)
    assert :ok = Session.cancel(id)
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :cancelled}}, 1_000
    assert Enum.map(Session.history(id), & &1.message.role) == [:user]
    send(worker, :go)

    send(
      Yach.Session.Registry.whereis({:server, id}),
      {:chunk, %Sycophant.StreamChunk{type: :text_delta, data: "late"}}
    )

    assert :idle = Session.status(id)
    assert :ok = Session.prompt(id, "again")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
  end

  @tag :tmp_dir
  test "cancel while running tools persists an interrupted result", %{tmp_dir: cwd} do
    call = %Sycophant.ToolCall{
      id: "cancel-call",
      name: "bash",
      arguments: %{"command" => "sleep 30"}
    }

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      response(model, messages, nil, [call])
    end)

    id = start_session(cwd: cwd)
    assert :ok = Session.prompt(id, "run")
    assert_receive %Yach.Event{type: :tool_call_started}
    assert :running_tools = Session.status(id)
    assert :ok = Session.cancel(id)

    assert_receive %Yach.Event{
      type: :tool_call_finished,
      data: %{result: {:error, %Yach.Error.Tool.Interrupted{}}}
    }

    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :cancelled}}, 1_000
    result = List.last(Session.history(id)).message
    assert result.content == "interrupted"
    assert result.metadata["status"] == "interrupted"
  end

  test "unexpected model crashes do not expose credentials or report successful telemetry" do
    Mimic.stub(Sycophant, :generate_text, fn _model, messages, _opts ->
      if List.last(messages).content == "exit" do
        exit({:provider_failure, "authorization Bearer test-sensitive-marker"})
      else
        raise "authorization Bearer test-sensitive-marker"
      end
    end)

    handler = "provider-failure-#{Ecto.UUID.generate()}"

    :ok =
      :telemetry.attach(
        handler,
        [:yach, :model_request, :stop],
        &__MODULE__.telemetry_event/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    id = start_session()

    for prompt <- ["raise", "exit"] do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = Session.prompt(id, prompt)

          assert_receive %Yach.Event{
                           type: :error,
                           data: %{error: %Yach.Error.Provider.RequestFailed{} = error}
                         },
                         1_000

          refute Exception.message(error) =~ "test-sensitive-marker"
          assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :error}}, 1_000
        end)

      refute log =~ "test-sensitive-marker"
      refute_receive {:telemetry, [:yach, :model_request, :stop], %{session_id: ^id}, _}, 50
    end
  end

  test "an unexpected model crash logs its type and stack, never its arguments" do
    Mimic.stub(Sycophant, :generate_text, fn _model, _messages, _opts ->
      String.to_integer("test-sensitive-marker")
    end)

    id = start_session()

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = Session.prompt(id, "go")
        assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :error}}, 1_000
      end)

    assert log =~ "model request crashed: ArgumentError"
    assert log =~ "binary_to_integer/1"
    refute log =~ "test-sensitive-marker"
  end

  test "a provider error ends the turn without preventing a later prompt" do
    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      if List.last(messages).content == "fail" do
        {:error, %Sycophant.Error.Provider.RateLimited{}}
      else
        response(model, messages, "ok")
      end
    end)

    id = start_session()
    assert :ok = Session.prompt(id, "fail")
    assert_receive %Yach.Event{type: :error, data: %{error: %Yach.Error.Provider.RequestFailed{}}}
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :error}}, 1_000
    assert :idle = Session.status(id)
    assert :ok = Session.prompt(id, "again")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
  end

  test "killing the server mid-stream loses only the partial assistant message" do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      if List.last(messages).content == "wait" do
        send(owner, {:blocked, self()})

        receive do
          :go -> response(model, messages, "stale")
        end
      else
        response(model, messages, "new reply")
      end
    end)

    id = start_session()
    assert :ok = Session.prompt(id, "wait")
    assert_receive {:blocked, _}
    old = Yach.Session.Registry.whereis({:server, id})
    Process.exit(old, :kill)
    await_restart(id, old)
    assert Enum.map(Session.history(id), & &1.message.role) == [:user]
    assert :ok = Session.prompt(id, "again")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
    assert Enum.map(Session.history(id), & &1.message.role) == [:user, :user, :assistant]
  end

  @tag :tmp_dir
  test "killing the server during a tool repairs the orphan and accepts another prompt", %{
    tmp_dir: cwd
  } do
    call = %Sycophant.ToolCall{
      id: "orphan-call",
      name: "bash",
      arguments: %{"command" => "sleep 30"}
    }

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      if List.last(messages).content == "run",
        do: response(model, messages, nil, [call]),
        else: response(model, messages, "done")
    end)

    id = start_session(cwd: cwd)
    assert :ok = Session.prompt(id, "run")
    assert_receive %Yach.Event{type: :tool_call_started}
    old = Yach.Session.Registry.whereis({:server, id})
    Process.exit(old, :kill)
    await_restart(id, old)
    assert List.last(Session.history(id)).message.content == "interrupted"
    assert :ok = Session.prompt(id, "again")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
  end

  test "two sessions stream independently and two clients receive one session's events" do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, opts ->
      text = List.last(messages).content
      opts[:stream].(%Sycophant.StreamChunk{type: :text_delta, data: text})
      response(model, messages, "reply to #{text}")
    end)

    first = start_session()
    second = start_session()

    subscriber =
      spawn(fn ->
        Session.subscribe(first)
        send(owner, :subscribed)
        forward_events(owner)
      end)

    assert_receive :subscribed
    monitor = Process.monitor(subscriber)
    assert :ok = Session.prompt(first, "alpha")
    assert :ok = Session.prompt(second, "beta")
    assert_receive %Yach.Event{session_id: ^first, type: :turn_finished}, 1_000
    assert_receive %Yach.Event{session_id: ^second, type: :turn_finished}, 1_000
    assert_receive {:subscriber, %Yach.Event{session_id: ^first, type: :turn_started}}, 1_000
    assert_receive {:subscriber, %Yach.Event{session_id: ^first, type: :text_delta}}, 1_000
    assert_receive {:subscriber, %Yach.Event{session_id: ^first, type: :turn_finished}}, 1_000
    assert Enum.map(Session.history(first), & &1.message.content) == ["alpha", "reply to alpha"]
    assert Enum.map(Session.history(second), & &1.message.content) == ["beta", "reply to beta"]
    assert_receive {:DOWN, ^monitor, :process, ^subscriber, :normal}, 1_000
  end

  @tag :tmp_dir
  test "emits session, turn, model and tool telemetry with session metadata", %{tmp_dir: cwd} do
    call = %Sycophant.ToolCall{
      id: "telemetry-call",
      name: "read",
      arguments: %{"path" => "a.txt"}
    }

    File.write!(Path.join(cwd, "a.txt"), "contents")

    events = [
      [:yach, :session, :start],
      [:yach, :session, :stop],
      [:yach, :turn, :start],
      [:yach, :turn, :stop],
      [:yach, :model_request, :start],
      [:yach, :model_request, :stop],
      [:yach, :model_request, :exception],
      [:yach, :tool_call, :start],
      [:yach, :tool_call, :stop],
      [:yach, :tool_call, :exception]
    ]

    handler = "turn-telemetry-#{Ecto.UUID.generate()}"
    :ok = :telemetry.attach_many(handler, events, &__MODULE__.telemetry_event/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    Mimic.expect(Sycophant, :generate_text, 2, fn model, messages, _opts ->
      if List.last(messages).role == :user,
        do: response(model, messages, nil, [call]),
        else: response(model, messages, "done")
    end)

    id = start_session(cwd: cwd)
    assert :ok = Session.prompt(id, "run")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
    assert :ok = Sessions.stop(id)

    for event <- events -- [[:yach, :model_request, :exception], [:yach, :tool_call, :exception]] do
      assert_receive {:telemetry, ^event, %{session_id: ^id} = metadata, measurement}, 1_000
      assert map_size(measurement) > 0
      if event == [:yach, :turn, :stop], do: assert(metadata.outcome == :completed)
    end
  end

  @tag :tmp_dir
  test "unchanged batches emit counts without interrupting tools or crossing turns", %{
    tmp_dir: cwd
  } do
    event = [:yach, :turn, :repeated_tools]
    handler = Ecto.UUID.generate()
    :ok = :telemetry.attach(handler, event, &__MODULE__.telemetry_event/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    File.write!(Path.join(cwd, "a.txt"), "contents")
    id = start_session(cwd: cwd)

    for step <- [1, 2, :done, 3, :done] do
      Mimic.expect(Sycophant, :generate_text, fn model, messages, _opts ->
        if step == :done do
          response(model, messages, "done")
        else
          calls =
            for path <- ["a.txt", "missing"] do
              %Sycophant.ToolCall{
                id: "#{step}-#{path}",
                name: "read",
                arguments: %{"path" => path}
              }
            end

          response(model, messages, nil, calls)
        end
      end)
    end

    assert :ok = Session.prompt(id, "first")
    assert_receive %Yach.Event{type: :turn_started, data: %{turn_id: turn_id}}
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 2_000
    assert_receive {:telemetry, ^event, metadata, counts}
    assert metadata == %{session_id: id, turn_id: turn_id}
    assert counts == %{period: 1, calls: 2, errors: 1}
    assert Enum.count(Session.history(id), &(&1.message.role == :tool_result)) == 4
    assert :ok = Session.prompt(id, "second")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 2_000
    refute_received {:telemetry, ^event, _, _}
  end

  @tag :tmp_dir
  test "telemetry reports model and tool task exceptions", %{tmp_dir: cwd} do
    call = %Sycophant.ToolCall{
      id: "exception-call",
      name: "read",
      arguments: %{"path" => "a.txt"}
    }

    Mimic.stub(Yach.Tools.Read, :call, fn _args, _ctx -> raise "tool task crashed" end)

    handler = "turn-exceptions-#{Ecto.UUID.generate()}"
    events = [[:yach, :model_request, :exception], [:yach, :tool_call, :exception]]
    :ok = :telemetry.attach_many(handler, events, &__MODULE__.telemetry_event/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      case List.last(messages) do
        %Sycophant.Message{role: :user, content: "explode"} -> raise "model task crashed"
        %Sycophant.Message{role: :user, content: "tool"} -> response(model, messages, nil, [call])
        %Sycophant.Message{role: :tool_result} -> response(model, messages, "done")
      end
    end)

    id = start_session(cwd: cwd)
    assert :ok = Session.prompt(id, "explode")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :error}}, 1_000
    assert_receive {:telemetry, [:yach, :model_request, :exception], %{session_id: ^id}, _}, 1_000
    assert :ok = Session.prompt(id, "tool")

    assert_receive %Yach.Event{
                     type: :tool_call_finished,
                     data: %{result: {:error, %Yach.Error.Tool.Crashed{}}}
                   },
                   1_000

    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
    assert_receive {:telemetry, [:yach, :tool_call, :exception], %{session_id: ^id}, _}, 1_000
    drain(id)
  end

  def telemetry_event(event, measurement, metadata, owner) do
    send(owner, {:telemetry, event, metadata, measurement})
  end

  defp forward_events(owner) do
    receive do
      %Yach.Event{type: :turn_finished} = event ->
        send(owner, {:subscriber, event})

      %Yach.Event{} = event ->
        send(owner, {:subscriber, event})
        forward_events(owner)
    end
  end

  # A crashed task is reported by :proc_lib while it exits, after the server saw
  # its result. Waiting for the mailbox keeps that report inside the test.
  defp drain(id), do: :sys.get_state(Yach.Session.Registry.whereis({:server, id}))

  defp await_restart(id, old, tries \\ 20)
  defp await_restart(_id, _old, 0), do: flunk("session server did not restart")

  defp await_restart(id, old, tries) do
    case Yach.Session.Registry.whereis({:server, id}) do
      pid when is_pid(pid) and pid != old ->
        assert Session.status(id) == :idle

      _ ->
        Process.sleep(50)
        await_restart(id, old, tries - 1)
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
