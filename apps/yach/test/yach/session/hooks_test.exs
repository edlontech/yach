defmodule Yach.Session.HooksTest do
  use Yach.DataCase

  alias Yach.MCP.Catalog
  alias Yach.Session
  alias Yach.Sessions
  alias Yach.Tool.Entry
  alias Yach.Tools.Read

  defmodule Rewrite do
    @moduledoc false
    def call("before_tool_call", %{"arguments" => arguments}, _ctx),
      do: {:continue, %{"arguments" => Map.put(arguments, "path", "b.txt")}}
  end

  defmodule Deny do
    @moduledoc false
    def call(_event, _payload, _ctx), do: {:deny, "not today"}
  end

  defmodule Pass do
    @moduledoc false
    def call(_event, _payload, _ctx), do: :ok
  end

  defmodule Extra do
    @moduledoc false
    def call("before_model_request", %{"context" => context}, _ctx),
      do: {:continue, %{"context" => context ++ ["EXTRA"]}}
  end

  defmodule RecordTool do
    @moduledoc false
    def call("before_tool_call", payload, _ctx) do
      send(:session_hooks_test, {:hook_tool, payload["tool"]})
      if payload["tool"] == "fake__destroy", do: {:deny, "no destroying"}, else: :ok
    end
  end

  setup do
    Mimic.set_mimic_global()
    :ok
  end

  describe "MCP proxy calls" do
    setup %{tmp_dir: tmp} do
      Process.register(self(), :session_hooks_test)
      home = Path.join(tmp, "home")
      Yach.MCPCase.start_catalog!(home)

      Yach.MCPCase.write_mcp_exs(
        home,
        ~s|fake: [transport: {:stdio, command: "elixir", args: #{inspect([Yach.MCPCase.fake_script()])}}]|
      )

      :ok = Catalog.reload(tmp)

      Mimic.stub(Yach.Plugins, :snapshot, fn _ ->
        {:ok,
         %{
           snapshot([hook("record", "before_tool_call", RecordTool)])
           | tools: Yach.Tool.Registry.list() ++ [Entry.from_module(Yach.Tools.MCP)]
         }}
      end)

      :ok
    end

    @tag :tmp_dir
    test "hooks, the prepared event and the result see the inner tool", %{tmp_dir: cwd} do
      script_tool_turn(%Sycophant.ToolCall{
        id: "c1",
        name: "mcp",
        arguments: %{"call" => "fake__echo", "args" => %{"text" => "hi"}}
      })

      id = start_session(cwd: cwd)
      assert :ok = Session.prompt(id, "echo")
      events = events_until(:tool_call_finished)

      assert_received {:hook_tool, "fake__echo"}
      refute_received {:hook_tool, "mcp"}

      assert %{name: "fake__echo"} =
               Enum.find_value(events, &(&1.type == :tool_call_prepared && &1.data))

      assert %{result: {:ok, "hi"}} = List.last(events).data
      assert_receive %Yach.Event{type: :turn_finished}, 1_000
      Yach.MCPCase.flush_catalog()
    end

    @tag :tmp_dir
    test "a hook denying the inner tool blocks it before the server starts for the call",
         %{tmp_dir: cwd} do
      Yach.MCPCase.forward_telemetry([[:yach, :mcp, :server, :start]])

      script_tool_turn(%Sycophant.ToolCall{
        id: "c1",
        name: "mcp",
        arguments: %{"call" => "fake__destroy"}
      })

      id = start_session(cwd: cwd)
      assert :ok = Session.prompt(id, "destroy")

      assert %{result: {:error, %Yach.Error.Hook.Denied{}}} =
               List.last(events_until(:tool_call_finished)).data

      assert_receive %Yach.Event{type: :turn_finished}, 1_000
      [_user, _assistant, result, _final] = Session.history(id)
      assert result.message.metadata["policy"] == "denied"
      refute_received {:telemetry, _, %{reason: :call}}
    end
  end

  @tag :tmp_dir
  test "a rewriting hook runs the tool with effective arguments and audits them", %{tmp_dir: cwd} do
    File.write!(Path.join(cwd, "a.txt"), "A\n")
    File.write!(Path.join(cwd, "b.txt"), "B\n")
    stub_snapshot([hook("rewrite", "before_tool_call", Rewrite)])
    script_tool_turn(%Sycophant.ToolCall{id: "c1", name: "read", arguments: %{"path" => "a.txt"}})

    id = start_session(cwd: cwd)
    assert :ok = Session.prompt(id, "read")

    before_finish = events_until(:tool_call_finished)

    assert %{tool_call_id: "c1", arguments: %{"path" => "b.txt"}} =
             Enum.find_value(before_finish, &(&1.type == :tool_call_prepared && &1.data))

    assert %{result: {:ok, "B\n"}} = List.last(before_finish).data
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000

    [_user, assistant, result, _final] = Session.history(id)
    assert [%{arguments: %{"path" => "a.txt"}}] = assistant.message.tool_calls
    assert result.message.metadata["effective_arguments"] == %{"path" => "b.txt"}
    assert result.message.metadata["policy"] == "allowed"
    assert result.message.metadata["hook_id"] == "rewrite"
    assert result.message.metadata["status"] == "ok"
  end

  test "a tool timeout reports the budget it was given, hook time included" do
    stub_snapshot([%{hook("pass", "before_tool_call", Pass) | timeout: 50}])
    script_tool_turn(%Sycophant.ToolCall{id: "c1", name: "read", arguments: %{"path" => "x"}})
    Mimic.stub(Yach.Tools.Read, :call, fn _args, _ctx -> Process.sleep(5_000) end)

    id = start_session(tool_timeout: 100)
    assert :ok = Session.prompt(id, "read")

    assert %{result: {:error, %Yach.Error.Tool.Timeout{timeout: 150}}} =
             List.last(events_until(:tool_call_finished)).data
  end

  test "a denying hook yields an error result and the turn continues" do
    stub_snapshot([hook("deny", "before_tool_call", Deny)])
    script_tool_turn(%Sycophant.ToolCall{id: "c1", name: "read", arguments: %{"path" => "x"}})
    Mimic.reject(&Read.call/2)

    id = start_session()
    assert :ok = Session.prompt(id, "read")

    assert_receive %Yach.Event{
      type: :tool_call_finished,
      data: %{result: {:error, %Yach.Error.Hook.Denied{hook_id: "deny"}}}
    }

    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
    [_user, _assistant, result, final] = Session.history(id)
    assert result.message.metadata["status"] == "error"
    assert result.message.metadata["policy"] == "denied"
    assert result.message.metadata["hook_id"] == "deny"
    assert final.message.content == "done"
  end

  test "unavailable policy fails tool calls closed without running the tool" do
    unavailable = %Yach.Error.Plugin.Unavailable{reason: "p needs install"}
    Mimic.expect(Yach.Plugins, :snapshot, fn _ -> {:ok, snapshot([])} end)
    Mimic.expect(Yach.Plugins, :snapshot, fn _ -> {:error, unavailable} end)
    Mimic.expect(Yach.Plugins, :snapshot, fn _ -> {:ok, snapshot([])} end)
    script_tool_turn(%Sycophant.ToolCall{id: "c1", name: "read", arguments: %{"path" => "x"}})
    Mimic.reject(&Read.call/2)

    id = start_session()
    assert :ok = Session.prompt(id, "read")

    assert_receive %Yach.Event{
      type: :tool_call_finished,
      data: %{result: {:error, ^unavailable}}
    }

    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
    [_user, _assistant, result, _final] = Session.history(id)
    assert result.message.metadata["policy"] == "unavailable"
    assert result.message.metadata["status"] == "error"
  end

  test "a model hook adds context to the system prompt" do
    owner = self()
    stub_snapshot([hook("extra", "before_model_request", Extra)])

    Mimic.expect(Sycophant, :generate_text, fn model, messages, _opts ->
      send(owner, {:system, hd(messages)})
      response(model, messages, "ok")
    end)

    id = start_session()
    assert :ok = Session.prompt(id, "hi")
    assert_receive {:system, %Sycophant.Message{role: :system, content: content}}
    assert String.ends_with?(content, "\n\nEXTRA")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
  end

  test "a denying model hook ends the turn with an error and no model call" do
    stub_snapshot([hook("deny", "before_model_request", Deny)])
    Mimic.reject(&Sycophant.generate_text/3)

    id = start_session()
    assert :ok = Session.prompt(id, "hi")
    assert_receive %Yach.Event{type: :error, data: %{error: %Yach.Error.Hook.Denied{}}}, 1_000
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :error}}, 1_000
  end

  test "a lost plugin node clears its segments" do
    id = start_session()
    server = Yach.Session.Registry.whereis({:server, id})
    segment = %{text: "line", color: nil, align: :left, priority: 0}
    :ok = GenServer.call(server, {:ui, :segment, "p", "w", segment})
    assert_receive %Yach.Event{type: :ui_segment, data: %{source: "p", segment: %{text: "line"}}}
    send(server, {:plugins, :node_down, "p"})
    assert_receive %Yach.Event{type: :ui_segment, data: %{source: "p", key: "w", segment: nil}}
  end

  defp events_until(type, acc \\ []) do
    assert_receive %Yach.Event{} = event, 1_000
    acc = acc ++ [event]
    if event.type == type, do: acc, else: events_until(type, acc)
  end

  defp hook(id, event, module),
    do: %{
      plugin_id: "test",
      hook_id: id,
      event: event,
      timeout: 1_000,
      node: :local,
      module: module
    }

  defp snapshot(hooks) do
    %{
      scope_keys: ["global"],
      safety: false,
      hooks: hooks,
      tools: Yach.Tool.Registry.list(),
      commands: []
    }
  end

  defp stub_snapshot(hooks),
    do: Mimic.stub(Yach.Plugins, :snapshot, fn _ -> {:ok, snapshot(hooks)} end)

  defp script_tool_turn(call) do
    Mimic.expect(Sycophant, :generate_text, 2, fn model, messages, _opts ->
      if List.last(messages).role == :user,
        do: response(model, messages, nil, [call]),
        else: response(model, messages, "done")
    end)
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
