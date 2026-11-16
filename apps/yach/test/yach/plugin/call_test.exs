defmodule Yach.Plugin.CallTest do
  use Yach.PluginCase, async: false

  alias Yach.Error.Plugin.CallbackFailed
  alias Yach.Error.Plugin.CallbackTimeout
  alias Yach.Plugin.Call

  setup do
    %{node: start_fixture_peer!()}
  end

  defp remote_tasks(node), do: :erpc.call(node, Task.Supervisor, :children, [Yach.SDK.Tasks])

  test "dispatches tools, commands and hooks to the peer", %{node: node} do
    ctx = %{session_id: "s", cwd: "/", tool_call_id: "c1", secret: "never"}

    assert Call.tool(node, "tool:fixture_echo", "yach_fixture", %{"text" => "hi"}, ctx) ==
             {:ok, "hi"}

    assert Call.tool(node, "tool:fixture_echo", "yach_fixture", %{"text" => "image"}, ctx) ==
             {:ok, "shot", [%{media_type: "image/png", data: "iVBORw0KGgo="}]}

    assert Call.command(node, "command:fixture_cmd", "yach_fixture", "", ctx) == :ok

    assert {:deny, "fixture policy denies"} =
             Call.hook(
               node,
               "hook:policy",
               "before_tool_call",
               %{"arguments" => %{"text" => "deny"}},
               ctx,
               5_000
             )

    assert {:continue, %{"arguments" => %{"text" => "HI"}}} =
             Call.hook(
               node,
               "hook:policy",
               "before_tool_call",
               %{"arguments" => %{"text" => "hi"}},
               ctx,
               5_000
             )

    assert {:error, %CallbackFailed{callback_id: "tool:fixture_echo", code: "exception"}} =
             Call.tool(node, "tool:fixture_echo", "yach_fixture", %{"text" => "raise"}, ctx)

    assert {:error, %CallbackFailed{code: "unknown_callback"}} =
             Call.tool(node, "tool:nope", "yach_fixture", %{}, ctx)
  end

  test "the plugin sees the session and UI keys of the context and nothing else", %{node: node} do
    ctx = %{
      session_id: "s",
      cwd: "/",
      tool_call_id: "c1",
      server: self(),
      ui_server: self(),
      handle: "helper",
      model: "m",
      deadline_ms: 1,
      secret: "never"
    }

    assert Call.tool(node, "tool:fixture_echo", "yach_fixture", %{"text" => "context"}, ctx) ==
             {:ok, "cwd,handle,model,server,session_id,settings,source,tool_call_id,ui_server"}
  end

  test "listeners return :ok, or the timeout or failure as an error", %{node: node} do
    payload = %{"model" => "m"}

    assert Call.listener(
             node,
             "listener:probe_model_changed",
             "model_changed",
             payload,
             %{},
             1_000
           ) ==
             :ok

    assert {:error, %CallbackTimeout{callback_id: "listener:slow_listener", timeout: 100}} =
             Call.listener(node, "listener:slow_listener", "turn_finished", %{}, %{}, 100)

    assert {:error, %CallbackFailed{code: "unknown_callback"}} =
             Call.listener(node, "listener:nope", "turn_finished", %{}, %{}, 1_000)
  end

  test "a timeout kills the remote task", %{node: node} do
    assert {:error, %CallbackTimeout{callback_id: "hook:slow", timeout: 100}} =
             Call.hook(node, "hook:slow", "before_tool_call", %{}, %{}, 100)

    assert await(fn -> remote_tasks(node) end, []) == []
  end

  test "killing the host caller kills the remote task through the link", %{node: node} do
    caller =
      spawn(fn ->
        Call.tool(node, "tool:fixture_echo", "yach_fixture", %{"text" => "sleep"}, %{})
      end)

    assert await(fn -> length(remote_tasks(node)) end, 1) == 1
    Process.exit(caller, :kill)
    assert await(fn -> remote_tasks(node) end, []) == []
  end
end
