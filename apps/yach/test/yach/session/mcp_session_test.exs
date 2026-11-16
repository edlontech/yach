defmodule Yach.Session.MCPSessionTest do
  @moduledoc """
  The MCP success criteria end to end: real sessions, the real plugin and MCP
  catalogs on a temporary home, the fake stdio server, and scripted model
  replies.
  """
  use Yach.DataCase, async: false
  use Yach.MCPCase

  @moduletag :tmp_dir

  alias Yach.MCP.Catalog
  alias Yach.MCP.Server
  alias Yach.Session
  alias Yach.Sessions
  alias Yach.Tools.MCP, as: MCPTool

  setup %{tmp_dir: tmp} do
    Mimic.set_mimic_global()
    home = Path.join(tmp, "home")
    cwd = Path.join(tmp, "project")
    File.mkdir_p!(home)
    File.mkdir_p!(cwd)
    start_catalog!(home)
    %{home: home, cwd: cwd}
  end

  defp fake(id, opts \\ ""),
    do:
      ~s|#{id}: [transport: {:stdio, command: "elixir", args: #{inspect([fake_script()])}}#{opts}]|

  defp declare(home, cwd, servers) do
    write_mcp_exs(home, servers)
    :ok = Catalog.reload(cwd)
  end

  defp names(cwd), do: Enum.map(Yach.Plugins.entries(cwd).tools, & &1.spec.name)

  defp await_probed(ids) do
    await(fn ->
      rows = Catalog.servers(["global"])
      Enum.all?(ids, fn id -> Enum.any?(rows, &(&1.id == id and &1.tool_count == 8)) end)
    end)
  end

  defp script(steps) do
    {:ok, agent} = Agent.start_link(fn -> steps end)

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      scripted(agent, model, messages)
    end)
  end

  defp scripted(agent, model, messages) do
    case next_step(agent) do
      {:calls, calls} -> response(model, messages, nil, calls)
      :done -> response(model, messages, "done")
    end
  end

  defp next_step(agent), do: Agent.get_and_update(agent, fn [step | rest] -> {step, rest} end)

  defp tool_call(id, name, arguments),
    do: %Sycophant.ToolCall{id: id, name: name, arguments: arguments}

  defp start_session(cwd, opts \\ []) do
    {:ok, id} = Sessions.start(Keyword.merge([model: "fake:m", cwd: cwd], opts))
    on_exit(fn -> Sessions.stop(id) end)
    :ok = Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)
    id
  end

  defp finished_results(id, prompt) do
    :ok = Session.prompt(id, prompt)
    collect_results([])
  end

  defp collect_results(acc) do
    receive do
      %Yach.Event{type: :tool_call_finished, data: %{result: result}} ->
        collect_results(acc ++ [result])

      %Yach.Event{type: :turn_finished} ->
        acc
    after
      5_000 -> flunk("turn did not finish; results so far: #{inspect(acc)}")
    end
  end

  test "only the proxy and chosen direct tools are listed; servers start stopped", ctx do
    declare(
      ctx.home,
      ctx.cwd,
      Enum.join([fake("fake", ~s|, direct_tools: ["echo"]|), fake("other")], ", ")
    )

    await_probed(["fake", "other"])

    mcp_names = Enum.filter(names(ctx.cwd), &(&1 == "mcp" or String.contains?(&1, "__")))
    assert Enum.sort(mcp_names) == ["fake__echo", "mcp"]

    await(fn -> Enum.all?(Catalog.servers(["global"]), &(&1.status == :stopped)) end)
    assert byte_size(JSON.encode!(Yach.Tool.normalize_spec!(MCPTool.spec()))) < 1_200
  end

  test "search then call through the proxy runs the server, which stops when idle", ctx do
    declare(ctx.home, ctx.cwd, fake("fake", ", idle_timeout: 1_000"))
    await_probed(["fake"])

    script([
      {:calls, [tool_call("c1", "mcp", %{"search" => "echo"})]},
      {:calls, [tool_call("c2", "mcp", %{"call" => "fake__echo", "args" => %{"text" => "hi"}})]},
      :done
    ])

    id = start_session(ctx.cwd)

    assert [{:ok, "fake__echo: Echoes the given text back"}, {:ok, "hi"}] =
             finished_results(id, "go")

    assert Enum.any?(
             Session.history(id),
             &(&1.message.role == :tool_result and &1.message.content == "hi")
           )

    assert %{status: :ready} = Server.status(Server.name("global", "fake"))
    await(fn -> Server.status(Server.name("global", "fake")).status == :stopped end)
  end

  test "a picture a proxied tool returns reaches the model after the tool results", ctx do
    declare(ctx.home, ctx.cwd, fake("fake"))
    await_probed(["fake"])
    script([{:calls, [tool_call("c1", "mcp", %{"call" => "fake__image"})]}, :done])

    id = start_session(ctx.cwd)

    assert [{:ok, "[image image/png, 0 kB; shown after the tool results]"}] =
             finished_results(id, "screenshot")

    assert [%{role: :user}, %{role: :assistant}, %{role: :tool_result}, held, _done] =
             Enum.map(Session.history(id), & &1.message)

    assert %{
             role: :user,
             content: [
               %Sycophant.Message.Content.Text{text: "[image from fake__image]"},
               %Sycophant.Message.Content.Image{media_type: "image/png", data: "iVBOR" <> _}
             ],
             metadata: %{"tool_images" => %{"tool_call_id" => "c1"}}
           } = held
  end

  test "a server killed mid-call fails that call and the next turn starts it again", ctx do
    declare(ctx.home, ctx.cwd, fake("fake", ~s|, direct_tools: ["crash", "echo"]|))
    await(fn -> "fake__crash" in names(ctx.cwd) end)

    script([
      {:calls, [tool_call("c1", "fake__crash", %{})]},
      :done,
      {:calls, [tool_call("c2", "fake__echo", %{"text" => "back"})]},
      :done
    ])

    id = start_session(ctx.cwd)
    assert [{:error, _}] = finished_results(id, "crash")
    assert [{:ok, "back"}] = finished_results(id, "echo")
  end

  test "an elicitation is answered through the attached client", ctx do
    declare(ctx.home, ctx.cwd, fake("fake"))
    await_probed(["fake"])
    script([{:calls, [tool_call("c1", "mcp", %{"call" => "fake__ask"})]}, :done])

    id = start_session(ctx.cwd)
    {:ok, client} = Session.attach_client(id)
    :ok = Session.prompt(id, "ask")

    assert_receive %Yach.Event{
                     type: :ui_request,
                     data: %{client_id: ^client, kind: :input} = request
                   },
                   5_000

    assert request.prompt =~ "Name?"
    :ok = Session.ui_reply(id, request.request_id, {:ok, "Ada"})

    assert_receive %Yach.Event{type: :tool_call_finished, data: %{result: {:ok, "hello Ada"}}},
                   5_000
  end

  test "a project .mcp.json counts only after the project is trusted", ctx do
    File.write!(
      Path.join(ctx.cwd, ".mcp.json"),
      JSON.encode!(%{
        "mcpServers" => %{"proj" => %{"command" => "elixir", "args" => [fake_script()]}}
      })
    )

    :ok = Yach.Plugins.reload(ctx.cwd)
    assert Catalog.servers(["global", Yach.ProjectTrust.scope_key(ctx.cwd)]) == []

    :ok = Yach.ProjectTrust.grant(ctx.cwd)
    :ok = Yach.Plugins.reload(ctx.cwd)

    assert [%{id: "proj", scope: :project}] =
             Catalog.servers(Yach.ProjectTrust.scope_keys(ctx.cwd))
  end

  test "the session's tool timeout caps a slow MCP call", ctx do
    declare(ctx.home, ctx.cwd, fake("fake", ~s|, direct_tools: ["slow"]|))
    await(fn -> "fake__slow" in names(ctx.cwd) end)
    script([{:calls, [tool_call("c1", "fake__slow", %{"ms" => 2_000})]}, :done])

    id = start_session(ctx.cwd, tool_timeout: 300)
    {elapsed, results} = :timer.tc(fn -> finished_results(id, "slow") end, :millisecond)

    assert [{:error, _}] = results
    assert elapsed < 1_000
    await(fn -> Server.status(Server.name("global", "fake")).in_flight == 0 end)
  end

  test "the safety hook asks before a destructive MCP tool and not before a read-only one", ctx do
    File.mkdir_p!(Path.join(ctx.cwd, ".yach"))
    File.write!(Path.join(ctx.cwd, ".yach/plugins.exs"), "%{plugins: []}")
    :ok = Yach.ProjectTrust.grant(ctx.cwd)
    declare(ctx.home, ctx.cwd, fake("fake", ~s|, direct_tools: ["destroy", "echo"]|))
    await(fn -> "fake__destroy" in names(ctx.cwd) end)

    script([
      {:calls, [tool_call("c1", "fake__destroy", %{})]},
      :done,
      {:calls, [tool_call("c2", "fake__echo", %{"text" => "fine"})]},
      :done
    ])

    id = start_session(ctx.cwd)
    {:ok, _client} = Session.attach_client(id)
    :ok = Session.prompt(id, "destroy")

    assert_receive %Yach.Event{type: :ui_request, data: %{kind: :select} = request}, 5_000
    assert String.starts_with?(request.prompt, "Run MCP tool?")
    :ok = Session.ui_reply(id, request.request_id, {:ok, ["Deny"]})

    assert_receive %Yach.Event{
                     type: :tool_call_finished,
                     data: %{result: {:error, %Yach.Error.Hook.Denied{hook_id: "safety"}}}
                   },
                   5_000

    assert_receive %Yach.Event{type: :turn_finished}, 5_000
    assert [{:ok, "fine"}] = finished_results(id, "echo")
    refute_received %Yach.Event{type: :ui_request}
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
