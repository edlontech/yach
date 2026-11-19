defmodule Yach.PortableHooks.AdaptersTest do
  use ExUnit.Case, async: true
  use Mimic

  alias Yach.PortableHooks.Handler

  defmodule Endpoint do
    @moduledoc false
    use Plug.Router
    plug(:match)
    plug(:dispatch)

    post "/hook" do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      [auth] = Plug.Conn.get_req_header(conn, "authorization")
      send(Process.whereis(:hook_test), {:hook, JSON.decode!(body), auth})
      Plug.Conn.send_resp(conn, 200, ~s|{"decision":"block"}|)
    end

    post "/redirect" do
      conn |> Plug.Conn.put_resp_header("location", "/hook") |> Plug.Conn.send_resp(302, "moved")
    end
  end

  @snapshot %{scope_keys: ["global"], safety: false, hooks: [], tools: [], commands: []}

  defp context, do: %{cwd: File.cwd!(), session_id: "s1", model: "fake:m"}

  test "http posts JSON with only allowed env vars and never follows redirects" do
    Process.register(self(), :hook_test)
    System.put_env("YACH_HOOK_TOKEN", "secret")

    bandit =
      start_supervised!({Bandit, plug: Endpoint, ip: :loopback, port: 0, startup_log: false})

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)

    handler = %{
      "type" => "http",
      "url" => "http://127.0.0.1:#{port}/hook",
      "headers" => %{"Authorization" => "Bearer $YACH_HOOK_TOKEN ${HOME}"},
      "allowedEnvVars" => ["YACH_HOOK_TOKEN"]
    }

    assert {:ok, %{"decision" => "block"}} = Handler.run(handler, %{"a" => 1}, context())
    assert_received {:hook, %{"a" => 1}, "Bearer secret"}

    redirect = %{handler | "url" => "http://127.0.0.1:#{port}/redirect"}
    assert {:error, {:http_status, 302}} = Handler.run(redirect, %{}, context())
  end

  test "prompt substitutes the input and requires a strict verdict" do
    stub(Yach.Provider, :request, fn "fake:small", _system, [message], _stream, opts ->
      assert opts[:tools] == []
      assert message.content =~ ~s|check {"x":1} costs $1|
      {:ok, Sycophant.Message.assistant(~s|{"ok": false, "reason": "no"}|)}
    end)

    handler = %{"type" => "prompt", "prompt" => "check $ARGUMENTS costs \\$1", "model" => "small"}

    assert {:ok, %{"ok" => false, "reason" => "no"}} =
             Handler.run(handler, %{"x" => 1}, context())

    stub(Yach.Provider, :request, fn _, _, _, _, _ ->
      {:ok, Sycophant.Message.assistant("sure, looks fine")}
    end)

    assert {:error, {:invalid_verdict, _}} = Handler.run(handler, %{}, context())
  end

  test "agent reads through the tool gate and refuses other tools" do
    stub(Yach.Plugins, :snapshot, fn _cwd -> {:ok, @snapshot} end)

    stub(Yach.Provider, :request, fn _, _, messages, _, opts ->
      assert [%{name: "read"}] = opts[:tools]

      case length(messages) do
        1 ->
          calls = [
            %Sycophant.ToolCall{id: "r", name: "read", arguments: %{"path" => "mix.exs"}},
            %Sycophant.ToolCall{id: "b", name: "bash", arguments: %{"command" => "rm -rf /"}}
          ]

          {:ok, %Sycophant.Message{role: :assistant, tool_calls: calls}}

        4 ->
          [_, _, read, bash] = messages
          assert read.content =~ "defmodule"
          assert bash.content == "only read is available"
          {:ok, Sycophant.Message.assistant(~s|{"ok": true}|)}
      end
    end)

    handler = %{"type" => "agent", "prompt" => "verify"}
    assert {:ok, %{"ok" => true}} = Handler.run(handler, %{}, context())
  end

  test "mcp_tool substitutes input, calls the inner tool and reads its text" do
    entry = %Yach.Tool.Entry{
      spec: %Sycophant.Tool{
        name: "srv__scan",
        description: "scan",
        parameters: %{"type" => "object"}
      },
      dispatch: {__MODULE__, :scan, [self()]}
    }

    stub(Yach.Plugins, :snapshot, fn _cwd -> {:ok, @snapshot} end)
    stub(Yach.MCP.Catalog, :entry, fn ["global"], "srv__scan" -> {:ok, entry} end)

    handler = %{
      "type" => "mcp_tool",
      "server" => "srv",
      "tool" => "scan",
      "input" => %{"path" => "${tool_input.file_path}", "note" => "at ${tool_input.line}"}
    }

    payload = %{"tool_input" => %{"file_path" => "a.ex", "line" => 3}}
    assert {:ok, %{"decision" => "block"}} = Handler.run(handler, payload, context())
    assert_received {:scan, %{"path" => "a.ex", "note" => "at 3"}, context}
    assert "hook:mcp:" <> _ = context.tool_call_id
  end

  @doc false
  def scan(test, arguments, context) do
    send(test, {:scan, arguments, context})
    {:ok, ~s|{"decision":"block"}|}
  end
end
