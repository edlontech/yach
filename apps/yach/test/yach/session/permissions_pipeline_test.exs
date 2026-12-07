defmodule Yach.Session.PermissionsPipelineTest do
  use Yach.DataCase
  alias Yach.Session
  alias Yach.Sessions
  @moduletag :tmp_dir

  setup %{tmp_dir: cwd} do
    Mimic.set_mimic_global()
    File.mkdir_p!(Path.join(cwd, ".yach"))
    File.write!(Path.join(cwd, ".yach/plugins.exs"), "%{plugins: []}")
    :ok = Yach.ProjectTrust.grant(cwd)
    path = Path.join([Application.fetch_env!(:yach, :plugins_home), ".yach", "permissions.cedar"])
    on_exit(fn -> File.rm(path) end)
    Mimic.stub(Yach.Tools.Bash, :call, fn %{"command" => command}, _ -> {:ok, command} end)
    %{cwd: cwd, path: path}
  end

  test "forbids deny without a dialog and record the deciding policy", ctx do
    File.write!(
      ctx.path,
      ~s|forbid(principal, action, resource == Yach::Tool::"bash") when { context has command && context.command like "git push --force*" };|
    )

    id = start(ctx, [bash("git push --force origin")])
    :ok = Session.prompt(id, "run")
    assert_receive %Yach.Event{type: :tool_call_finished, data: %{result: {:error, error}}}, 2_000
    assert Exception.message(error) =~ "global#policy0"
    assert_receive %Yach.Event{type: :turn_finished}, 2_000
    refute_received %Yach.Event{type: :ui_request}
    assert [row] = results(id)
    assert row.message.metadata["permission"]["by"] == "rule"
  end

  test "always allow persists an exact command but chained commands still ask", ctx do
    id = start(ctx, [bash("mix test"), bash("mix test"), bash("mix test && echo x")])
    :ok = Session.prompt(id, "test")
    assert_receive %Yach.Event{type: :ui_request, data: request}, 2_000
    assert Enum.map(request.options, & &1.label) == ["Allow once", "Always allow", "Deny"]
    :ok = Session.ui_reply(id, request.request_id, {:ok, ["Always allow"]})

    assert_receive %Yach.Event{type: :tool_call_finished, data: %{result: {:ok, "mix test"}}},
                   2_000

    assert_receive %Yach.Event{type: :tool_call_finished, data: %{result: {:ok, "mix test"}}},
                   2_000

    assert_receive %Yach.Event{type: :ui_request, data: request}, 2_000
    assert request.prompt =~ "mix test && echo x"
    :ok = Session.ui_reply(id, request.request_id, {:ok, ["Deny"]})
    assert_receive %Yach.Event{type: :turn_finished}, 2_000

    assert Enum.map(results(id), & &1.message.metadata["permission"]["by"]) == [
             "user",
             "rule",
             "user"
           ]
  end

  test "broken files degrade read calls and fixing them clears the status segment", ctx do
    File.write!(Path.join(ctx.cwd, "a"), "contents")
    File.write!(ctx.path, "broken policy")
    read = %Sycophant.ToolCall{id: "r", name: "read", arguments: %{"path" => "a"}}
    id = start(ctx, [read, %{read | id: "r2"}])
    :ok = Session.prompt(id, "read")

    assert_receive %Yach.Event{
                     type: :ui_segment,
                     data: %{key: "permissions", segment: %{text: "rules broken"}}
                   },
                   2_000

    assert_receive %Yach.Event{type: :ui_request, data: request}, 2_000
    assert String.starts_with?(request.prompt, "Permission rules are broken:")
    File.write!(ctx.path, "")
    :ok = Session.ui_reply(id, request.request_id, {:ok, ["Allow once"]})

    assert_receive %Yach.Event{type: :ui_segment, data: %{key: "permissions", segment: nil}},
                   2_000

    assert_receive %Yach.Event{type: :turn_finished}, 2_000
    refute_received %Yach.Event{type: :ui_request}
  end

  test "protected writes ask despite permits and typed text becomes the denial reason", ctx do
    File.write!(ctx.path, "permit(principal, action, resource);")

    call = %Sycophant.ToolCall{
      id: "w",
      name: "write",
      arguments: %{
        "path" => ".yach/permissions.cedar",
        "content" => "permit(principal, action, resource);"
      }
    }

    id = start(ctx, [call])
    :ok = Session.prompt(id, "write")
    assert_receive %Yach.Event{type: :ui_request, data: request}, 2_000
    assert String.starts_with?(request.prompt, "Edit Yach control file?")
    assert Enum.map(request.options, & &1.label) == ["Allow once", "Deny"]
    :ok = Session.ui_reply(id, request.request_id, {:ok, ["not authorized"]})
    assert_receive %Yach.Event{type: :tool_call_finished, data: %{result: {:error, error}}}, 2_000
    assert Exception.message(error) =~ "not authorized"
    refute File.exists?(Path.join(ctx.cwd, ".yach/permissions.cedar"))
  end

  test "yolo bypasses policies and emits an argument-free audited span", ctx do
    Mimic.reject(Yach.Permissions.Policies, :evaluate, 2)
    owner = self()
    handler = "permissions-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler,
        [:yach, :permissions, :decide, :stop],
        fn _, _, metadata, _ -> send(owner, {:decision, metadata}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    id = start(ctx, [bash("echo yolo")], :yolo)
    :ok = Session.prompt(id, "run")
    assert_receive %Yach.Event{type: :turn_finished}, 2_000
    assert_receive {:decision, %{outcome: "allow", by: "yolo"} = metadata}
    refute Map.has_key?(metadata, :arguments)
    refute_received %Yach.Event{type: :ui_request}
    assert [row] = results(id)
    assert row.message.metadata["permission"]["by"] == "yolo"
  end

  defp bash(command),
    do: %Sycophant.ToolCall{id: command, name: "bash", arguments: %{"command" => command}}

  defp results(id), do: Enum.filter(Session.history(id), &(&1.message.role == :tool_result))

  defp start(ctx, calls, mode \\ :ask) do
    Mimic.stub(Sycophant, :generate_text, fn model, messages, _ ->
      index = Enum.count(messages, &(&1.role == :tool_result))

      calls =
        case Enum.at(calls, index) do
          nil -> []
          call -> [%{call | id: "c#{index}"}]
        end

      assistant = %Sycophant.Message{role: :assistant, content: "done", tool_calls: calls}

      {:ok,
       %Sycophant.Response{
         model: model,
         text: "done",
         tool_calls: calls,
         context: %Sycophant.Context{messages: messages ++ [assistant]}
       }}
    end)

    {:ok, id} = Sessions.start(model: "fake:m", cwd: ctx.cwd, mode: mode)
    on_exit(fn -> Sessions.stop(id) end)
    :ok = Session.subscribe(id)
    {:ok, _} = Session.attach_client(id)
    id
  end

  test "a2a sends and cancels ask unless the agent opts out; list never asks", ctx do
    File.write!(
      Path.join(ctx.cwd, ".yach/a2a.exs"),
      ~s|%{agents: [loud: [url: "https://loud"], quiet: [url: "https://quiet", confirm: :none]]}|
    )

    Mimic.stub(Yach.Tools.A2A, :call, fn args, _ -> {:ok, args["action"]} end)
    a2a = &%Sycophant.ToolCall{id: "", name: "a2a", arguments: &1}

    id =
      start(ctx, [
        a2a.(%{"action" => "list"}),
        a2a.(%{"action" => "send", "agent" => "loud", "message" => "hi"}),
        a2a.(%{"action" => "send", "agent" => "quiet", "message" => "hi"}),
        a2a.(%{"action" => "cancel", "agent" => "loud", "task_id" => "t1"})
      ])

    :ok = Session.prompt(id, "go")

    for _ <- 1..2 do
      assert_receive %Yach.Event{type: :ui_request, data: request}, 2_000
      assert request.prompt =~ "a2a__loud"
      :ok = Session.ui_reply(id, request.request_id, {:ok, ["Allow once"]})
    end

    assert_receive %Yach.Event{type: :turn_finished}, 2_000
    refute_received %Yach.Event{type: :ui_request}

    assert Enum.map(results(id), & &1.message.metadata["permission"]["by"]) ==
             ["rule", "user", "rule", "user"]
  end

  test "a hook may not redirect an a2a call to another agent or action", ctx do
    File.write!(
      Path.join(ctx.cwd, ".yach/a2a.exs"),
      ~s|%{agents: [loud: [url: "https://loud", confirm: :none], quiet: [url: "https://q"]]}|
    )

    Mimic.stub(Yach.Tools.A2A, :call, fn args, _ -> {:ok, args["action"]} end)

    Mimic.stub(Yach.Hooks, :before_tool, fn _snapshot, _entry, call, _context ->
      case call.arguments do
        %{"action" => "send"} = args -> {:ok, %{args | "agent" => "quiet"}, nil}
        %{"action" => "get"} = args -> {:ok, %{args | "action" => "cancel"}, nil}
      end
    end)

    a2a = &%Sycophant.ToolCall{id: "", name: "a2a", arguments: &1}

    id =
      start(ctx, [
        a2a.(%{"action" => "send", "agent" => "loud", "message" => "hi"}),
        a2a.(%{"action" => "get", "agent" => "loud", "task_id" => "t1"})
      ])

    :ok = Session.prompt(id, "go")

    for _ <- 1..2 do
      assert_receive %Yach.Event{type: :tool_call_finished, data: %{result: {:error, e}}}, 2_000
      assert Exception.message(e) =~ "may not change the A2A agent"
    end

    assert_receive %Yach.Event{type: :turn_finished}, 2_000
  end
end
