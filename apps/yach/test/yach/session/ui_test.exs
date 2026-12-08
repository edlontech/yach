defmodule Yach.Session.UITest do
  use Yach.DataCase

  alias Yach.Command.Entry
  alias Yach.SDK.Auth
  alias Yach.Session

  setup do
    owner = self()

    register("confirm", fn args, ctx ->
      opts = if args == "fast", do: [timeout: 50], else: []
      send(owner, {:confirm_result, Yach.UI.confirm(ctx, "Proceed?", opts)})
      :ok
    end)

    register("select", fn args, ctx ->
      options = [%{label: "A", description: "first"}, %{label: "B", description: nil}]
      result = Yach.UI.select(ctx, "Pick?", options, multi: args == "multi")
      send(owner, {:select_result, result})
      :ok
    end)

    register("notice", fn _args, ctx ->
      Yach.UI.notify(ctx, "before")
      Yach.UI.segment(ctx, "w", "line 1")
      :ok
    end)

    %{id: start_session()}
  end

  defp register(name, fun) do
    unique = name <> "_#{System.unique_integer([:positive])}"
    Process.put({:command, name}, unique)

    :ok =
      Yach.Command.Registry.register(%Entry{
        name: unique,
        description: "t",
        dispatch: {__MODULE__, :dispatch, [fun]}
      })
  end

  def dispatch(fun, args, ctx), do: fun.(args, ctx)

  defp command(id, name, args \\ ""),
    do: Session.command(id, Process.get({:command, name}), args)

  defp start_session do
    {:ok, id} = Yach.Sessions.start(model: "fake:m")
    on_exit(fn -> Yach.Sessions.stop(id) end)
    :ok = Session.subscribe(id)
    id
  end

  test "targets ui_server when present", %{id: id} do
    other_id = start_session()
    {:ok, client_id} = Session.attach_client(other_id)
    {:ok, _} = Session.attach_client(id)

    context = %{
      server: Yach.Session.Registry.whereis({:server, id}),
      ui_server: Yach.Session.Registry.whereis({:server, other_id}),
      handle: "engineer-1"
    }

    caller = Task.async(fn -> Yach.UI.select(context, "Pick?", [%{label: "A"}]) end)

    assert_receive %Yach.Event{
      session_id: ^other_id,
      type: :ui_request,
      data: %{request_id: ref, client_id: ^client_id, agent: "engineer-1"}
    }

    assert :ok = Session.ui_reply(other_id, ref, {:ok, ["A"]})
    assert Task.await(caller) == {:ok, ["A"]}
    refute_received %Yach.Event{session_id: ^id, type: :ui_request}
  end

  test "interactive requests include the agent handle or nil", %{id: id} do
    {:ok, _} = Session.attach_client(id)
    server = Yach.Session.Registry.whereis({:server, id})

    for handle <- ["engineer-1", nil], kind <- [:confirm, :input, :select] do
      context = if handle, do: %{server: server, handle: handle}, else: %{server: server}

      caller =
        Task.async(fn ->
          case kind do
            :confirm -> Yach.UI.confirm(context, "Proceed?", [])
            :input -> Yach.UI.input(context, "Name?", [])
            :select -> Yach.UI.select(context, "Pick?", [%{label: "A"}])
          end
        end)

      assert_receive %Yach.Event{
        type: :ui_request,
        data: %{request_id: ref, kind: ^kind, agent: ^handle}
      }

      reply =
        case kind do
          :confirm -> {:ok, true}
          :input -> {:ok, "Ada"}
          :select -> {:ok, ["A"]}
        end

      assert :ok = Session.ui_reply(id, ref, reply)
      assert Task.await(caller) == reply
    end
  end

  test "the ui_server closes the request when its caller exits", %{id: id} do
    other_id = start_session()
    {:ok, _} = Session.attach_client(other_id)

    context = %{
      server: Yach.Session.Registry.whereis({:server, id}),
      ui_server: Yach.Session.Registry.whereis({:server, other_id}),
      handle: "engineer-1"
    }

    caller = spawn(fn -> Yach.UI.input(context, "Name?", []) end)
    on_exit(fn -> Process.exit(caller, :kill) end)

    assert_receive %Yach.Event{
      session_id: ^other_id,
      type: :ui_request,
      data: %{request_id: ref}
    }

    Process.exit(caller, :kill)

    assert_receive %Yach.Event{
      session_id: ^other_id,
      type: :ui_request_closed,
      data: %{request_id: ^ref}
    }

    assert Session.ui_reply(other_id, ref, {:ok, "Ada"}) == {:error, :unknown_request}
  end

  test "noninteractive calls still target context.server", %{id: id} do
    other_id = start_session()

    context = %{
      server: Yach.Session.Registry.whereis({:server, id}),
      ui_server: Yach.Session.Registry.whereis({:server, other_id})
    }

    assert :ok = Yach.UI.notify(context, "notice")
    assert :ok = Yach.UI.segment(context, "status", "working")
    assert :ok = Yach.UI.open_url(context, "https://example.com")

    for type <- [:ui_notify, :ui_segment, :ui_open_url] do
      assert_receive %Yach.Event{session_id: ^id, type: ^type}
      refute_received %Yach.Event{session_id: ^other_id, type: ^type}
    end
  end

  test "a confirm request reaches the attached client and its reply resolves the call", %{id: id} do
    {:ok, client_id} = Session.attach_client(id)
    :ok = command(id, "confirm")

    assert_receive %Yach.Event{
      type: :ui_request,
      data: %{
        request_id: ref,
        client_id: ^client_id,
        kind: :confirm,
        prompt: "Proceed?",
        source: "core"
      }
    }

    stranger = Task.async(fn -> Session.ui_reply(id, ref, {:ok, true}) end)
    assert Task.await(stranger) == {:error, :unknown_request}

    assert :ok = Session.ui_reply(id, ref, {:ok, true})
    assert_receive {:confirm_result, {:ok, true}}
    assert_receive %Yach.Event{type: :ui_request_closed, data: %{request_id: ^ref}}
    assert_receive %Yach.Event{type: :command_finished, data: %{result: :ok}}
    assert Session.ui_reply(id, ref, {:ok, false}) == {:error, :unknown_request}
  end

  test "no client, timeout and client loss are errors, never approval", %{id: id} do
    :ok = command(id, "confirm")
    assert_receive {:confirm_result, {:error, :no_client}}

    {:ok, _} = Session.attach_client(id)
    :ok = command(id, "confirm", "fast")
    assert_receive %Yach.Event{type: :ui_request, data: %{request_id: ref}}
    assert_receive {:confirm_result, {:error, :timeout}}, 500
    assert_receive %Yach.Event{type: :ui_request_closed, data: %{request_id: ^ref}}

    owner = self()

    client =
      spawn(fn ->
        {:ok, _} = Session.attach_client(id)
        send(owner, :attached)
        receive do: (:die -> :ok)
      end)

    assert_receive :attached
    :ok = Session.detach_client(id)
    :ok = command(id, "confirm")
    assert_receive %Yach.Event{type: :ui_request, data: %{request_id: ref2}}
    send(client, :die)
    assert_receive {:confirm_result, {:error, :client_lost}}
    assert_receive %Yach.Event{type: :ui_request_closed, data: %{request_id: ^ref2}}
  end

  test "a select request carries its options and resolves with the chosen labels", %{id: id} do
    {:ok, client_id} = Session.attach_client(id)
    :ok = command(id, "select")

    assert_receive %Yach.Event{
      type: :ui_request,
      data: %{
        request_id: ref,
        client_id: ^client_id,
        kind: :select,
        prompt: "Pick?",
        source: "core",
        options: [%{label: "A", description: "first"}, %{label: "B", description: nil}],
        multi: false
      }
    }

    assert :ok = Session.ui_reply(id, ref, {:ok, ["B"]})
    assert_receive {:select_result, {:ok, ["B"]}}
    assert_receive %Yach.Event{type: :ui_request_closed, data: %{request_id: ^ref}}

    :ok = command(id, "select", "multi")
    assert_receive %Yach.Event{type: :ui_request, data: %{request_id: ref2, multi: true}}
    assert :ok = Session.ui_reply(id, ref2, {:ok, ["A", "B"]})
    assert_receive {:select_result, {:ok, ["A", "B"]}}
  end

  test "a select reply that is not a list of strings is a cancel", %{id: id} do
    :ok = command(id, "select")
    assert_receive {:select_result, {:error, :no_client}}

    {:ok, _} = Session.attach_client(id)
    :ok = command(id, "select")
    assert_receive %Yach.Event{type: :ui_request, data: %{request_id: ref}}
    assert :ok = Session.ui_reply(id, ref, {:ok, "B"})
    assert_receive {:select_result, {:error, :cancelled}}

    :ok = command(id, "select")
    assert_receive %Yach.Event{type: :ui_request, data: %{request_id: ref2}}
    assert :ok = Session.ui_reply(id, ref2, {:ok, [1]})
    assert_receive {:select_result, {:error, :cancelled}}
  end

  test "the oldest attached client is selected and a declined confirm is {:ok, false}", %{id: id} do
    owner = self()

    first =
      spawn(fn ->
        {:ok, cid} = Session.attach_client(id)
        send(owner, {:first, cid})

        receive do
          {:reply, ref} -> send(owner, {:first_reply, Session.ui_reply(id, ref, {:ok, false})})
        end
      end)

    assert_receive {:first, first_id}
    {:ok, _second} = Session.attach_client(id)
    :ok = command(id, "confirm")
    assert_receive %Yach.Event{type: :ui_request, data: %{request_id: ref, client_id: ^first_id}}
    send(first, {:reply, ref})
    assert_receive {:first_reply, :ok}
    assert_receive {:confirm_result, {:ok, false}}
  end

  test "notify and segment are published before the command finishes", %{id: id} do
    :ok = command(id, "notice")
    assert_receive %Yach.Event{type: :ui_notify, data: %{text: "before"}}

    assert_receive %Yach.Event{
      type: :ui_segment,
      data: %{source: "core", key: "w", segment: %{text: "line 1"}}
    }

    assert_receive %Yach.Event{type: :command_finished}
    refute_received %Yach.Event{type: :ui_notify}

    GenStateMachine.cast(Yach.Session.Registry.whereis({:server, id}), {:clear_source, "core"})
    assert_receive %Yach.Event{type: :ui_segment, data: %{source: "core", key: "w", segment: nil}}
  end

  test "open_url broadcasts http(s) links and rejects other schemes", %{id: id} do
    owner = self()

    register("open", fn url, ctx ->
      send(owner, {:open_result, Yach.UI.open_url(ctx, url)})
      :ok
    end)

    :ok = command(id, "open", "https://example.com/a")
    assert_receive %Yach.Event{type: :ui_open_url, data: %{url: "https://example.com/a"}}
    assert_receive {:open_result, :ok}

    :ok = command(id, "open", "file:///etc/passwd")
    assert_receive {:open_result, {:error, :unsupported}}
    refute_received %Yach.Event{type: :ui_open_url}

    assert Yach.UI.open_url(%{}, "https://example.com") == :ok
  end

  test "segments are set, replaced and removed per source and key", %{id: id} do
    register("segment", fn args, ctx ->
      text = if args == "nil", do: nil, else: args
      Yach.UI.segment(ctx, "k", text, color: :green, align: :right, priority: 2)
    end)

    :ok = command(id, "segment", "first")

    assert_receive %Yach.Event{
      type: :ui_segment,
      data: %{
        source: "core",
        key: "k",
        segment: %{text: "first", color: :green, align: :right, priority: 2}
      }
    }

    :ok = command(id, "segment", "second")
    assert_receive %Yach.Event{type: :ui_segment, data: %{segment: %{text: "second"}}}
    assert %{{"core", "k"} => %{text: "second"}} = Session.segments(id)

    :ok = command(id, "segment", "nil")
    assert_receive %Yach.Event{type: :ui_segment, data: %{key: "k", segment: nil}}
    assert Session.segments(id) == %{}
  end

  test "segment text is sanitized and malformed segments are refused", %{id: id} do
    server = Yach.Session.Registry.whereis({:server, id})
    set = &GenStateMachine.call(server, {:ui, :segment, "p", &1, segment(&2)})

    assert :ok = set.("esc", "\e[31mred\nline")

    assert_receive %Yach.Event{
      type: :ui_segment,
      data: %{key: "esc", segment: %{text: "[31mred line"}}
    }

    assert :ok = set.("long", String.duplicate("a", 60))
    long = String.duplicate("a", 39) <> "\u2026"
    assert_receive %Yach.Event{type: :ui_segment, data: %{key: "long", segment: %{text: ^long}}}

    assert :ok = set.("esc", "   ")
    assert_receive %Yach.Event{type: :ui_segment, data: %{key: "esc", segment: nil}}
    assert Map.keys(Session.segments(id)) == [{"p", "long"}]

    for bad <- [%{text: 1}, %{segment("t") | color: :pink}, %{segment("t") | text: <<255>>}] do
      assert GenStateMachine.call(server, {:ui, :segment, "p", "k", bad}) ==
               {:error, :unsupported}
    end

    GenStateMachine.cast(server, {:clear_source, "p"})
    assert_receive %Yach.Event{type: :ui_segment, data: %{source: "p", key: "long", segment: nil}}
    assert Session.segments(id) == %{}
  end

  defp segment(text), do: %{text: text, color: nil, align: :left, priority: 0}

  test "Yach.SDK.Session.info/1 answers through the context server", %{id: id} do
    owner = self()

    register("info", fn _args, ctx ->
      send(owner, {:info, Yach.SDK.Session.info(ctx)})
      :ok
    end)

    :ok = command(id, "info")
    assert_receive {:info, {:ok, %{id: ^id, model: "fake:m"}}}
  end

  test "Auth.credential/2 answers through the context server", %{id: id} do
    owner = self()

    register("token", fn args, ctx ->
      send(owner, {:token, Auth.credential(ctx, String.to_atom(args))})
      :ok
    end)

    :ok = command(id, "token", "chatgpt")
    assert_receive {:token, {:error, %Yach.Error.Provider.ChatGPT{reason: :signed_out}}}

    :ok = command(id, "token", "no_such_provider")
    assert_receive {:token, {:error, :not_found}}
  end

  test "a bad confirm timeout never reaches the server", %{id: id} do
    server = Yach.Session.Registry.whereis({:server, id})
    assert_raise ArgumentError, fn -> Yach.UI.confirm(%{server: server}, "x", timeout: -5) end

    assert GenStateMachine.call(server, {:ui, :confirm, "core", "x", -5, %{agent: nil}}) ==
             {:error, :unsupported}

    assert Process.alive?(server)
  end

  test "an input request returns the client's text; anything else is a cancel", %{id: id} do
    owner = self()

    register("input", fn args, ctx ->
      opts = if args == "fast", do: [timeout: 50], else: []
      send(owner, {:input_result, Yach.UI.input(ctx, "Name?", opts)})
      :ok
    end)

    handler = "ui-input-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:yach, :ui, :request, :stop],
      fn _event, _measurements, meta, _ -> send(owner, {:ui_stop, meta.kind, meta.outcome}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    :ok = command(id, "input")
    assert_receive {:input_result, {:error, :no_client}}

    {:ok, _} = Session.attach_client(id)

    for {reply, expected} <- [
          {{:ok, "typed"}, {:ok, "typed"}},
          {{:error, :cancelled}, {:error, :cancelled}},
          {{:ok, true}, {:error, :cancelled}}
        ] do
      :ok = command(id, "input")

      assert_receive %Yach.Event{
        type: :ui_request,
        data: %{request_id: ref, kind: :input, prompt: "Name?"}
      }

      :ok = Session.ui_reply(id, ref, reply)
      assert_receive {:input_result, ^expected}
    end

    assert_receive {:ui_stop, :input, :ok}

    :ok = command(id, "input", "fast")
    assert_receive {:input_result, {:error, :timeout}}, 500
  end
end
