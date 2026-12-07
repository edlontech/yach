defmodule Yach.Session.CompactionFlowTest do
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Session.Compaction
  alias Yach.Sessions

  @big String.duplicate("x", 100_000)

  defmodule Summary do
    @moduledoc false
    def call("before_compact", _payload, _ctx), do: {:continue, %{"summary" => "HOOKED"}}
  end

  defmodule Deny do
    @moduledoc false
    def call("before_compact", _payload, _ctx), do: {:deny, "keep it all"}
  end

  setup do
    Mimic.set_mimic_global()
    :ok
  end

  test "the marker carries the task list and todo changes leave the system prompt alone" do
    stub_model(fn
      :summary, messages, _opts -> response(messages, "SUMMARY")
      :turn, messages, _opts -> response(messages, "reply")
    end)

    id = start_session()
    prime(id)
    assert_receive {:request, :turn, [%{role: :system} = system | _]}

    server = Yach.Session.Registry.whereis({:server, id})
    assert {:ok, _} = GenServer.call(server, {:todo, %{"action" => "create", "subject" => "a"}})
    assert :ok = Session.prompt(id, "two")
    events_until(:turn_finished)

    marker = Enum.find(Session.history(id), &Compaction.marker?/1)
    assert marker.message.content =~ "<tasks>\n#1 [ ] a\n</tasks>"
    assert_receive {:request, :turn, [^system | _]}
  end

  test "a marker without tasks has no task block" do
    stub_model(fn
      :summary, messages, _opts -> response(messages, "SUMMARY")
      :turn, messages, _opts -> response(messages, "reply")
    end)

    id = start_session()
    {_events, history} = compact_once(id)
    marker = Enum.find(history, &Compaction.marker?/1)
    refute marker.message.content =~ "<tasks>"
  end

  test "compacts before the next prompt once usage crosses the threshold" do
    handler = "compaction-#{Ecto.UUID.generate()}"

    :ok =
      :telemetry.attach(
        handler,
        [:yach, :compaction, :stop],
        &__MODULE__.telemetry_event/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    stub_model(fn
      :summary, messages, opts ->
        opts[:stream].(%Sycophant.StreamChunk{type: :text_delta, data: "leak"})
        response(messages, "SUMMARY")

      :turn, messages, _opts ->
        response(messages, "reply")
    end)

    id = start_session()
    {events, history} = compact_once(id)
    refute Enum.any?(events, &match?(%Yach.Event{type: :text_delta, data: %{text: "leak"}}, &1))
    assert_receive {:request, :turn, _first}
    assert_receive {:request, :summary, summary}
    assert_receive {:request, :turn, followup}

    [user1, assistant1, user2, marker, _assistant2] = history
    assert Compaction.marker?(marker)
    assert marker.message.content =~ "SUMMARY"
    assert marker.message.metadata["compaction"]["first_kept_id"] == assistant1.id
    assert marker.message.metadata["compaction"]["reason"] == "auto"

    assert [%{role: :system} | rest] = summary
    {view, [instruction]} = Enum.split(rest, -1)
    assert view == Enum.map([user1, assistant1, user2], & &1.message)
    assert instruction.content =~ "Write a markdown summary"

    assert [%{role: :system} | sent] = followup
    assert sent == Enum.map([marker, assistant1, user2], & &1.message)

    assert_receive {:telemetry, [:yach, :compaction, :stop],
                    %{session_id: ^id, reason: :auto, outcome: :ok}, _}
  end

  test "the event sequence shows compaction before the turn's request" do
    stub_model(fn
      :summary, messages, _opts -> response(messages, "SUMMARY")
      :turn, messages, _opts -> response(messages, "reply")
    end)

    id = start_session()
    {events, _history} = compact_once(id)

    assert Enum.map(events, &describe/1) == [
             :turn_started,
             {:message, :user},
             {:compaction_started, :auto},
             {:status, :compacting},
             {:message, :marker},
             {:compaction_finished, :ok},
             {:status, :generating},
             {:message, :assistant},
             {:status, :idle},
             {:turn_finished, :completed}
           ]

    finished = Enum.find(events, &(&1.type == :compaction_finished))
    assert finished.data.reason == :auto
    assert finished.data.tokens_before >= 110_000
  end

  @tag :tmp_dir
  test "compacts mid-turn when a tool result pushes the estimate over", %{tmp_dir: cwd} do
    File.write!(Path.join(cwd, "a.txt"), String.duplicate("y", 4_000))
    call = %Sycophant.ToolCall{id: "read-call", name: "read", arguments: %{"path" => "a.txt"}}

    stub_model(fn
      :summary, messages, _opts ->
        response(messages, "SUMMARY")

      :turn, messages, _opts ->
        if List.last(messages).role == :user,
          do: response(messages, nil, 102_000, [call]),
          else: response(messages, "done")
    end)

    id = start_session(cwd: cwd)
    assert :ok = Session.prompt(id, "read it")
    events = events_until(:turn_finished)
    assert List.last(events).data.outcome == :completed
    assert {:compaction_finished, :ok} in Enum.map(events, &describe/1)

    assert_receive {:request, :turn, _first}
    assert_receive {:request, :summary, _summary}
    assert_receive {:request, :turn, followup}

    [_user, assistant, result, marker, final] = Session.history(id)
    assert Compaction.marker?(marker)
    assert final.message.content == "done"
    assert tl(followup) == Enum.map([marker, assistant, result], & &1.message)
  end

  test "the compact tool stores the model's summary before the next request" do
    call = %Sycophant.ToolCall{
      id: "compact-call",
      name: "compact",
      arguments: %{"summary" => "MODEL SUMMARY"}
    }

    stub_model(fn
      :summary, messages, _opts ->
        response(messages, "SUMMARY")

      :turn, messages, _opts ->
        if List.last(messages).role == :user,
          do: response(messages, nil, 1, [call]),
          else: response(messages, "done")
    end)

    id = start_session()
    assert :ok = Session.prompt(id, "wrap up")
    events = events_until(:turn_finished)
    assert List.last(events).data.outcome == :completed
    assert {:compaction_finished, :ok} in Enum.map(events, &describe/1)

    assert_receive {:request, :turn, _first}
    assert_receive {:request, :turn, followup}
    refute_received {:request, :summary, _}

    [_user, assistant, result, marker, final] = Session.history(id)
    assert Compaction.marker?(marker)
    assert marker.message.content =~ "<summary>\nMODEL SUMMARY\n</summary>"
    assert final.message.content == "done"
    assert tl(followup) == Enum.map([marker, assistant, result], & &1.message)
  end

  test "a hook-supplied summary is stored without a summary request" do
    stub_snapshot([hook("summary", Summary)])

    stub_model(fn
      :summary, messages, _opts -> response(messages, "SUMMARY")
      :turn, messages, _opts -> response(messages, "reply")
    end)

    id = start_session()
    {events, history} = compact_once(id)
    assert {:compaction_finished, :ok} in Enum.map(events, &describe/1)
    marker = Enum.find(history, &Compaction.marker?/1)
    assert marker.message.content =~ "HOOKED"
    assert_receive {:request, :turn, _}
    assert_receive {:request, :turn, _}
    refute_received {:request, :summary, _}
  end

  test "a denying hook stores no marker and the turn completes" do
    stub_snapshot([hook("deny", Deny)])

    stub_model(fn
      :summary, messages, _opts -> response(messages, "SUMMARY")
      :turn, messages, _opts -> response(messages, "reply")
    end)

    id = start_session()
    {events, history} = compact_once(id)

    assert %{outcome: {:error, %Yach.Error.Hook.Denied{hook_id: "deny"}}} =
             Enum.find(events, &(&1.type == :compaction_finished)).data

    assert List.last(events).data.outcome == :completed
    refute Enum.any?(history, &Compaction.marker?/1)
    refute_received {:request, :summary, _}
  end

  test "a failed summary request still completes the turn" do
    stub_model(fn
      :summary, _messages, _opts -> {:error, %Sycophant.Error.Provider.RateLimited{}}
      :turn, messages, _opts -> response(messages, "reply")
    end)

    id = start_session()
    {events, history} = compact_once(id)

    assert %{outcome: {:error, %Yach.Error.Provider.RequestFailed{}}} =
             Enum.find(events, &(&1.type == :compaction_finished)).data

    assert List.last(events).data.outcome == :completed
    refute Enum.any?(history, &Compaction.marker?/1)
  end

  test "an empty summary is a failure" do
    stub_model(fn
      :summary, messages, _opts -> response(messages, "")
      :turn, messages, _opts -> response(messages, "reply")
    end)

    id = start_session()
    {events, history} = compact_once(id)

    assert %{outcome: {:error, %Yach.Error.Provider.RequestFailed{cause: %RuntimeError{}}}} =
             Enum.find(events, &(&1.type == :compaction_finished)).data

    refute Enum.any?(history, &Compaction.marker?/1)
  end

  test "cancel while compacting stores nothing and keeps the queue" do
    owner = self()

    stub_model(fn
      :summary, messages, _opts ->
        send(owner, {:blocked, self()})
        receive do: (:go -> response(messages, "SUMMARY"))

      :turn, messages, _opts ->
        response(messages, "reply")
    end)

    id = start_session()
    prime(id)
    assert :ok = Session.prompt(id, "two")
    assert_receive {:blocked, _worker}, 1_000
    assert :compacting = Session.status(id)
    assert {:queued, queued} = Session.prompt(id, "three")
    assert :ok = Session.cancel(id)

    assert_receive %Yach.Event{
                     type: :compaction_finished,
                     data: %{reason: :auto, outcome: :cancelled}
                   },
                   1_000

    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :cancelled}}, 1_000
    refute Enum.any?(Session.history(id), &Compaction.marker?/1)

    assert_receive %Yach.Event{
                     type: :prompt_dequeued,
                     data: %{prompt_id: ^queued, reason: :started}
                   },
                   1_000

    assert_receive {:blocked, worker}, 1_000
    send(worker, :go)
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
    assert user_messages(id) == [@big, "two", "three"]
  end

  test "a prompt sent while compacting joins the turn after the compaction" do
    owner = self()

    stub_model(fn
      :summary, messages, _opts ->
        send(owner, {:blocked, self()})
        receive do: (:go -> response(messages, "SUMMARY"))

      :turn, messages, _opts ->
        response(messages, "reply")
    end)

    id = start_session()
    prime(id)
    assert_receive {:request, :turn, _primed}
    assert :ok = Session.prompt(id, "two")
    assert_receive {:blocked, worker}, 1_000
    assert {:queued, queued} = Session.prompt(id, "three")
    assert_receive %Yach.Event{type: :prompt_queued, data: %{prompt_id: ^queued}}
    send(worker, :go)

    assert_receive %Yach.Event{
                     type: :prompt_dequeued,
                     data: %{prompt_id: ^queued, reason: :started}
                   },
                   1_000

    assert_receive {:request, :turn, messages}
    assert %{role: :user, content: "three"} = List.last(messages)
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
    refute_receive %Yach.Event{type: :turn_finished}, 300
    assert user_messages(id) == [@big, "two", "three"]
    assert Enum.count(Session.history(id), &Compaction.marker?/1) == 1
  end

  test "a restarted server sends the same compacted messages" do
    stub_model(fn
      :summary, messages, _opts -> response(messages, "SUMMARY")
      :turn, messages, _opts -> response(messages, "reply")
    end)

    id = start_session()
    compact_once(id)
    assert_receive {:request, :turn, _}
    assert_receive {:request, :summary, _}
    assert_receive {:request, :turn, before_restart}

    old = Yach.Session.Registry.whereis({:server, id})
    Process.exit(old, :kill)
    await_restart(id, old)

    assert :ok = Session.prompt(id, "three")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
    assert_receive {:request, :turn, after_restart}
    refute_received {:request, :summary, _}

    assert wire(Enum.take(after_restart, length(before_restart))) == wire(before_restart)

    assert Enum.map(Enum.drop(after_restart, length(before_restart)), & &1.content) ==
             ["reply", "three"]
  end

  test "a fork from before the marker sends the full uncompacted history" do
    stub_model(fn
      :summary, messages, _opts -> response(messages, "SUMMARY")
      :turn, messages, _opts -> response(messages, "reply")
    end)

    id = start_session()
    {_events, [user1, assistant1, user2, _marker, _assistant2]} = compact_once(id)
    assert_receive {:request, :turn, _}
    assert_receive {:request, :summary, _}
    assert_receive {:request, :turn, _}

    {:ok, fork} = Sessions.fork(id, user2.id)
    on_exit(fn -> Sessions.stop(fork) end)
    Session.subscribe(fork)
    on_exit(fn -> Session.unsubscribe(fork) end)
    assert :ok = Session.set_model(fork, "fake:m")

    assert :ok = Session.prompt(fork, "forked")
    assert_receive %Yach.Event{session_id: ^fork, type: :turn_finished}, 1_000
    assert_receive {:request, :turn, messages}

    assert wire(tl(messages)) ==
             wire(
               Enum.map([user1, assistant1, user2], & &1.message) ++
                 [Enum.at(Session.history(fork), 3).message]
             )
  end

  test "an overflow compacts and retries without broadcasting the initial error" do
    stub_model(fn
      :summary, messages, _opts ->
        response(messages, "OVERFLOW SUMMARY")

      :turn, messages, _opts ->
        if Enum.any?(messages, &(&1.content =~ "<summary>")),
          do: response(messages, "recovered"),
          else:
            {:error,
             %Sycophant.Error.Provider.BadRequest{status: 400, body: "prompt is too long"}}
    end)

    id = start_session()
    assert :ok = Session.prompt(id, "hello")
    events = events_until(:turn_finished)
    assert List.last(events).data.outcome == :completed
    refute Enum.any?(events, &(&1.type == :error))
    assert {:compaction_started, :overflow} in Enum.map(events, &describe/1)
    assert_receive {:request, :turn, _}
    assert_receive {:request, :summary, _}
    assert_receive {:request, :turn, _}
    refute_received {:request, _, _}
    markers = Enum.filter(Session.history(id), &Compaction.marker?/1)
    assert [marker] = markers
    assert marker.message.metadata["compaction"]["reason"] == "overflow"
    assert List.last(Session.history(id)).message.content == "recovered"
  end

  test "a failed overflow summary ends the turn without retrying" do
    stub_model(fn
      :summary, _messages, _opts ->
        {:error, %Sycophant.Error.Provider.RateLimited{}}

      :turn, _messages, _opts ->
        {:error, %Sycophant.Error.Provider.BadRequest{status: 400, body: "prompt is too long"}}
    end)

    id = start_session()
    assert :ok = Session.prompt(id, "hello")
    events = events_until(:turn_finished)
    assert List.last(events).data.outcome == :error

    assert %{reason: :overflow, outcome: {:error, %Yach.Error.Provider.RequestFailed{}}} =
             Enum.find(events, &(&1.type == :compaction_finished)).data

    refute Enum.any?(events, &(&1.type == :error))
    refute Enum.any?(Session.history(id), &Compaction.marker?/1)
    assert_receive {:request, :turn, _}
    assert_receive {:request, :summary, _}
    refute_received {:request, _, _}
  end

  test "a second overflow ends the turn and the next turn gets its own retry" do
    stub_model(fn
      :summary, messages, _opts ->
        response(messages, "SUMMARY")

      :turn, _messages, _opts ->
        {:error, %Sycophant.Error.Provider.BadRequest{status: 400, body: "prompt is too long"}}
    end)

    id = start_session()

    for prompt <- ["one", "two"] do
      assert :ok = Session.prompt(id, prompt)
      events = events_until(:turn_finished)
      assert List.last(events).data.outcome == :error
      assert Enum.count(events, &(&1.type == :compaction_started)) == 1
      assert Enum.count(events, &(&1.type == :error)) == 1
      assert_receive {:request, :turn, _}
      assert_receive {:request, :summary, _}
      assert_receive {:request, :turn, _}
      refute_received {:request, _, _}
    end

    assert Enum.count(Session.history(id), &Compaction.marker?/1) == 2
  end

  @tag :tmp_dir
  test "overflow summaries truncate tool result copies but preserve stored results", %{
    tmp_dir: cwd
  } do
    text = String.duplicate("y", 4_000)
    File.write!(Path.join(cwd, "long.txt"), text)
    call = %Sycophant.ToolCall{id: "long-read", name: "read", arguments: %{"path" => "long.txt"}}

    stub_model(fn
      :summary, messages, _opts ->
        response(messages, "SUMMARY")

      :turn, messages, _opts ->
        cond do
          Enum.any?(
            messages,
            &(is_binary(&1.content) and String.contains?(&1.content, "<summary>"))
          ) ->
            response(messages, "done")

          List.last(messages).role == :user ->
            response(messages, nil, 1, [call])

          true ->
            {:error,
             %Sycophant.Error.Provider.BadRequest{status: 400, body: "prompt is too long"}}
        end
    end)

    id = start_session(cwd: cwd)
    assert :ok = Session.prompt(id, "read it")
    assert List.last(events_until(:turn_finished)).data.outcome == :completed
    assert_receive {:request, :turn, _}
    assert_receive {:request, :turn, original}
    assert_receive {:request, :summary, summary}
    assert_receive {:request, :turn, retry}
    refute_received {:request, _, _}
    assert Enum.find(original, &(&1.role == :tool_result)).content == text

    assert Enum.find(summary, &(&1.role == :tool_result)).content ==
             String.duplicate("y", 2_000) <> "\n[truncated for summary]"

    assert Enum.find(retry, &(&1.role == :tool_result)).content == text

    assert Enum.find(Session.history(id), &(&1.message.role == :tool_result)).message.content ==
             text
  end

  test "a non-overflow bad request ends the turn without compacting" do
    stub_model(fn :turn, _messages, _opts ->
      {:error, %Sycophant.Error.Provider.BadRequest{status: 400, body: "invalid tool schema"}}
    end)

    id = start_session()
    assert :ok = Session.prompt(id, "hello")
    events = events_until(:turn_finished)
    assert List.last(events).data.outcome == :error
    assert Enum.any?(events, &(&1.type == :error))
    refute Enum.any?(events, &(&1.type == :compaction_started))
    refute Enum.any?(Session.history(id), &Compaction.marker?/1)
    assert_receive {:request, :turn, _}
    refute_received {:request, _, _}
  end

  test "manual compaction summarizes idle history with instructions without starting a turn" do
    stub_model(fn
      :summary, messages, _opts -> response(messages, "MANUAL SUMMARY")
      :turn, messages, _opts -> response(messages, "reply")
    end)

    id = start_session()
    assert :ok = Session.prompt(id, "hello")
    events_until(:turn_finished)
    assert :ok = Session.compact(id, "focus on X")
    events = events_until(:compaction_finished)
    assert {:compaction_started, :manual} in Enum.map(events, &describe/1)
    assert List.last(events).data.outcome == :ok
    assert :idle = Session.status(id)
    refute Enum.any?(events, &(&1.type == :turn_started))
    refute_received %Yach.Event{type: :turn_finished}
    assert_receive {:request, :summary, messages}
    assert List.last(messages).content =~ "focus on X"
    assert [marker] = Enum.filter(Session.history(id), &Compaction.marker?/1)
    assert marker.message.metadata["compaction"]["reason"] == "manual"
  end

  test "manual compaction rejects empty history and busy sessions without changing them" do
    owner = self()

    stub_model(fn :turn, messages, _opts ->
      send(owner, {:blocked, self()})
      receive do: (:go -> response(messages, "reply"))
    end)

    id = start_session()

    assert {:error, %Yach.Error.Invalid.NothingToCompact{session_id: ^id}} =
             Session.compact(id, nil)

    assert :idle = Session.status(id)
    assert :ok = Session.prompt(id, "hello")
    assert_receive {:blocked, worker}, 1_000
    history = Session.history(id)
    assert {:error, %Yach.Error.Invalid.SessionBusy{session_id: ^id}} = Session.compact(id, nil)
    assert Session.history(id) == history
    assert :generating = Session.status(id)
    refute_received %Yach.Event{type: :compaction_started}
    send(worker, :go)
    events_until(:turn_finished)
  end

  test "manual compaction drains queued prompts after success or failure" do
    owner = self()

    stub_model(fn
      :summary, messages, _opts ->
        send(owner, {:blocked, self()})

        receive do
          :go -> response(messages, "SUMMARY")
          :fail -> {:error, %Sycophant.Error.Provider.RateLimited{}}
        end

      :turn, messages, _opts ->
        response(messages, "reply")
    end)

    for outcome <- [:go, :fail] do
      id = start_session()
      assert :ok = Session.prompt(id, "hello")
      events_until(:turn_finished)
      assert :ok = Session.compact(id, nil)
      assert_receive {:blocked, worker}, 1_000
      assert {:error, %Yach.Error.Invalid.SessionBusy{}} = Session.compact(id, nil)
      assert {:queued, queued} = Session.prompt(id, "queued")
      send(worker, outcome)
      events = events_until(:turn_finished)
      finished = Enum.find(events, &(&1.type == :compaction_finished))

      case outcome do
        :go -> assert finished.data.outcome == :ok
        :fail -> assert {:error, %Yach.Error.Provider.RequestFailed{}} = finished.data.outcome
      end

      assert Enum.any?(
               events,
               &match?(
                 %Yach.Event{
                   type: :prompt_dequeued,
                   data: %{prompt_id: ^queued, reason: :started}
                 },
                 &1
               )
             )

      assert List.last(events).data.outcome == :completed
      assert :idle = Session.status(id)
      assert user_messages(id) == ["hello", "queued"]

      assert Enum.count(Session.history(id), &Compaction.marker?/1) ==
               if(outcome == :go, do: 1, else: 0)
    end
  end

  test "cancel during manual compaction stores nothing and drains the queue without finishing the compaction as a turn" do
    owner = self()

    stub_model(fn
      :summary, messages, _opts ->
        send(owner, {:blocked, self()})
        receive do: (:go -> response(messages, "SUMMARY"))

      :turn, messages, _opts ->
        response(messages, "reply")
    end)

    id = start_session()
    assert :ok = Session.prompt(id, "hello")
    events_until(:turn_finished)
    assert :ok = Session.compact(id, nil)
    assert_receive {:blocked, worker}, 1_000
    monitor = Process.monitor(worker)
    assert {:queued, queued} = Session.prompt(id, "queued")
    assert :ok = Session.cancel(id)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}, 1_000
    events = events_until(:compaction_finished)
    assert %{reason: :manual, outcome: :cancelled} = List.last(events).data
    dequeued_events = events_until(:prompt_dequeued)
    assert %{prompt_id: ^queued, reason: :started} = List.last(dequeued_events).data
    started_events = events_until(:turn_started)
    finished_events = events_until(:turn_finished)
    assert %{outcome: :completed} = List.last(finished_events).data

    refute Enum.any?(
             events ++ dequeued_events ++ started_events ++ finished_events,
             &match?(%Yach.Event{type: :turn_finished, data: %{outcome: :cancelled}}, &1)
           )

    refute_received %Yach.Event{type: :turn_finished, data: %{outcome: :cancelled}}
    assert :idle = Session.status(id)
    assert Session.queue(id) == []
    assert user_messages(id) == ["hello", "queued"]
    refute Enum.any?(Session.history(id), &Compaction.marker?/1)
  end

  def telemetry_event(event, measurement, metadata, owner),
    do: send(owner, {:telemetry, event, metadata, measurement})

  defp wire(messages) do
    for message <- messages,
        do: {message.role, message.content, message.tool_calls || [], message.tool_call_id}
  end

  defp compact_once(id) do
    prime(id)
    assert :ok = Session.prompt(id, "two")
    events = events_until(:turn_finished)
    {events, Session.history(id)}
  end

  defp prime(id) do
    assert :ok = Session.prompt(id, @big)
    assert %{outcome: :completed} = List.last(events_until(:turn_finished)).data
  end

  defp describe(%Yach.Event{type: :status_changed, data: %{status: status}}),
    do: {:status, status}

  defp describe(%Yach.Event{type: :message, data: %{message: row}}),
    do: {:message, if(Compaction.marker?(row), do: :marker, else: row.message.role)}

  defp describe(%Yach.Event{type: :compaction_started, data: %{reason: reason}}),
    do: {:compaction_started, reason}

  defp describe(%Yach.Event{type: :compaction_finished, data: %{outcome: outcome}}),
    do: {:compaction_finished, outcome}

  defp describe(%Yach.Event{type: :turn_finished, data: %{outcome: outcome}}),
    do: {:turn_finished, outcome}

  defp describe(%Yach.Event{type: type}), do: type

  defp events_until(type, acc \\ []) do
    assert_receive %Yach.Event{} = event, 1_000
    acc = acc ++ [event]
    if event.type == type, do: acc, else: events_until(type, acc)
  end

  defp stub_model(respond) do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn _model, messages, opts ->
      kind =
        if is_binary(List.last(messages).content) and
             String.starts_with?(List.last(messages).content, "Write a markdown summary"),
           do: :summary,
           else: :turn

      send(owner, {:request, kind, messages})
      respond.(kind, messages, opts)
    end)
  end

  defp hook(id, module),
    do: %{
      plugin_id: "test",
      hook_id: id,
      event: "before_compact",
      timeout: 1_000,
      node: :local,
      module: module
    }

  defp stub_snapshot(hooks) do
    snapshot = %{
      scope_keys: ["global"],
      safety: false,
      hooks: hooks,
      tools: Yach.Tool.Registry.list(),
      commands: []
    }

    Mimic.stub(Yach.Plugins, :snapshot, fn _ -> {:ok, snapshot} end)
  end

  defp user_messages(id) do
    for %{message: %{role: :user, content: text}} = row <- Session.history(id),
        not Compaction.marker?(row),
        do: text
  end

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
    {:ok, id} = Sessions.start(Keyword.merge([model: "openai:gpt-4o-mini"], opts))
    on_exit(fn -> Sessions.stop(id) end)
    Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)
    id
  end

  defp response(messages, text, input_tokens \\ nil, calls \\ []) do
    input_tokens =
      input_tokens || if List.last(messages).content == @big, do: 110_000, else: 1

    assistant = %Sycophant.Message{role: :assistant, content: text, tool_calls: calls}

    {:ok,
     %Sycophant.Response{
       model: "openai:gpt-4o-mini",
       text: text,
       tool_calls: calls,
       finish_reason: if(calls == [], do: :stop, else: :tool_use),
       usage: %Sycophant.Usage{input_tokens: input_tokens, output_tokens: 1},
       context: %Sycophant.Context{messages: messages ++ [assistant]}
     }}
  end
end
