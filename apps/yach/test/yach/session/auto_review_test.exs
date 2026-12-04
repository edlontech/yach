defmodule Yach.Session.AutoReviewTest do
  use Yach.DataCase
  alias Yach.Permissions.Reviewer
  alias Yach.Session
  alias Yach.Sessions

  @moduletag :tmp_dir

  setup %{tmp_dir: cwd} do
    Mimic.set_mimic_global()
    File.mkdir_p!(Path.join(cwd, ".yach"))
    File.write!(Path.join(cwd, ".yach/plugins.exs"), "%{plugins: []}")
    :ok = Yach.ProjectTrust.grant(cwd)
    owner = self()

    Mimic.stub(Yach.Tools.Bash, :call, fn _, _ ->
      send(owner, :tool_ran)
      {:ok, "ran"}
    end)

    %{cwd: cwd}
  end

  test "reviewer allow runs headlessly and audits the rationale", ctx do
    Mimic.stub(Reviewer, :review, fn _, _, _ -> {:ok, verdict(:allow)} end)
    id = start(ctx, 1)
    :ok = Session.prompt(id, "run")
    assert_receive %Yach.Event{type: :turn_finished}, 2_000
    assert_received :tool_ran
    refute_received %Yach.Event{type: :ui_request}
    assert [row] = results(id)

    assert row.message.metadata["permission"] == %{
             "outcome" => "allow",
             "by" => "reviewer",
             "policies" => [],
             "rationale" => "review rationale"
           }
  end

  test "a low risk reviewer denial runs without asking and audits the rationale", ctx do
    Mimic.stub(Reviewer, :review, fn _, _, _ ->
      {:ok, %{outcome: :deny, risk_level: "low", rationale: "outside the request"}}
    end)

    id = start(ctx, 1)
    {:ok, _} = Session.attach_client(id)
    :ok = Session.prompt(id, "run")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 2_000
    assert_received :tool_ran
    refute_received %Yach.Event{type: :ui_request}
    assert [row] = results(id)

    assert %{"outcome" => "allow", "by" => "reviewer", "rationale" => "outside the request"} =
             row.message.metadata["permission"]
  end

  test "reviewer denies with the no-workaround instruction without running the tool", ctx do
    Mimic.stub(Reviewer, :review, fn _, _, _ -> {:ok, verdict(:deny)} end)
    id = start(ctx, 1)
    :ok = Session.prompt(id, "run")
    assert_receive %Yach.Event{type: :turn_finished}, 2_000
    assert [row] = results(id)
    assert row.message.content =~ "auto-review denied (risk: high)"
    assert row.message.content =~ "review rationale"
    assert row.message.content =~ "Do not pursue this outcome"
    refute_received :tool_ran
  end

  test "reviewer deny asks the attached user with the rationale and runs on approval", ctx do
    Mimic.stub(Reviewer, :review, fn _, _, _ -> {:ok, verdict(:deny)} end)
    id = start(ctx, 1)
    {:ok, _} = Session.attach_client(id)
    :ok = Session.prompt(id, "run")
    assert_receive %Yach.Event{type: :ui_request, data: request}, 2_000
    assert request.prompt =~ "Auto-review flagged this (risk: high): review rationale"
    assert request.prompt =~ "Run command?"
    :ok = Session.ui_reply(id, request.request_id, {:ok, ["Allow once"]})
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 2_000
    assert_received :tool_ran
    assert [row] = results(id)
    assert row.message.metadata["permission"]["by"] == "user"
  end

  test "remember and typed denials after a reviewer denial append review notes", ctx do
    cedar =
      Path.join([Application.fetch_env!(:yach, :plugins_home), ".yach", "permissions.cedar"])

    notes = Yach.Permissions.Notes.path(ctx.cwd)
    on_exit(fn -> File.rm(notes) end)
    Mimic.stub(Reviewer, :review, fn _, _, _ -> {:ok, verdict(:deny)} end)

    calls =
      for command <- ["mix test", "git push", "rm -rf x"],
          do: %Sycophant.ToolCall{id: command, name: "bash", arguments: %{"command" => command}}

    id = start(ctx, 3, calls)
    {:ok, _} = Session.attach_client(id)
    :ok = Session.prompt(id, "run")

    for reply <- ["Remember for this project", "not now, I push myself", "Deny"] do
      assert_receive %Yach.Event{type: :ui_request, data: request}, 2_000
      refute Enum.any?(request.options, &(&1.label == "Always allow"))
      :ok = Session.ui_reply(id, request.request_id, {:ok, [reply]})
    end

    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 2_000
    refute File.exists?(cedar)

    assert ["# Review notes for " <> _, allowed, declined] =
             notes |> File.read!() |> String.split("\n", trim: true)

    assert String.ends_with?(allowed, "allowed bash `mix test`")
    refute allowed =~ "review rationale"

    assert declined =~ ~s|declined bash `git push`, saying: "not now, I push myself"|
    refute declined =~ "review rationale"
  end

  test "remembering an MCP tool saves a project rule that allows the whole tool", ctx do
    cedar =
      Path.join([Application.fetch_env!(:yach, :plugins_home), ".yach", "permissions.cedar"])

    notes = Yach.Permissions.Notes.path(ctx.cwd)
    on_exit(fn -> Enum.each([cedar, notes], &File.rm/1) end)
    owner = self()
    proxy = Yach.Tool.Entry.from_module(Yach.Tools.MCP)

    Mimic.stub(Yach.MCP.Catalog, :entry, fn _scopes, name ->
      {:ok,
       %{proxy | spec: %{proxy.spec | name: name}, dispatch: {__MODULE__, :mcp_tool, [owner]}}}
    end)

    Mimic.stub(Yach.MCP.Catalog, :policy, fn _, _ -> :confirm end)
    Mimic.expect(Reviewer, :review, fn _, _, _ -> {:ok, verdict(:deny)} end)

    calls =
      for query <- ["a", "b"],
          do: %Sycophant.ToolCall{
            id: query,
            name: "mcp",
            arguments: %{"call" => "fake__save", "args" => %{"query" => query}}
          }

    id = start(ctx, 2, calls)
    {:ok, _} = Session.attach_client(id)
    :ok = Session.prompt(id, "run")
    assert_receive %Yach.Event{type: :ui_request, data: request}, 2_000
    remember = Enum.find(request.options, &(&1.label == "Remember for this project"))
    assert remember.description =~ "permissions.cedar"
    :ok = Session.ui_reply(id, request.request_id, {:ok, ["Remember for this project"]})
    assert_receive %Yach.Event{type: :turn_finished}, 2_000

    assert_received {:mcp_called, %{"query" => "a"}}
    assert_received {:mcp_called, %{"query" => "b"}}
    refute_received %Yach.Event{type: :ui_request}
    assert File.read!(cedar) =~ ~s|resource == Yach::Tool::"fake__save"|
    refute File.exists?(notes)
  end

  def mcp_tool(owner, arguments, _context) do
    send(owner, {:mcp_called, arguments})
    {:ok, "saved"}
  end

  test "a remembered write outside the project keeps the full path in the note", ctx do
    notes = Yach.Permissions.Notes.path(ctx.cwd)
    path = Path.join(Path.dirname(ctx.cwd), String.duplicate("spec-", 30) <> "ledger.md")
    on_exit(fn -> Enum.each([notes, path], &File.rm/1) end)
    Mimic.stub(Reviewer, :review, fn _, _, _ -> {:ok, verdict(:deny)} end)

    call = %Sycophant.ToolCall{
      id: "w",
      name: "write",
      arguments: %{"path" => path, "content" => "done"}
    }

    id = start(ctx, 1, [call])
    {:ok, _} = Session.attach_client(id)
    :ok = Session.prompt(id, "run")
    assert_receive %Yach.Event{type: :ui_request, data: request}, 2_000
    :ok = Session.ui_reply(id, request.request_id, {:ok, ["Remember for this project"]})
    assert_receive %Yach.Event{type: :turn_finished}, 2_000

    assert File.read!(notes) =~ "allowed write `#{path}`\n"
  end

  test "repeated reviewer denials keep asking the user instead of stopping the turn", ctx do
    Mimic.stub(Reviewer, :review, fn _, _, _ -> {:ok, verdict(:deny)} end)
    id = start(ctx, 4)
    {:ok, _} = Session.attach_client(id)
    :ok = Session.prompt(id, "run")

    for _ <- 1..4 do
      assert_receive %Yach.Event{type: :ui_request, data: request}, 2_000
      :ok = Session.ui_reply(id, request.request_id, {:ok, ["Deny"]})
    end

    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 2_000
    assert length(results(id)) == 4
    assert Enum.all?(results(id), &(&1.message.content =~ "user declined"))
    refute_received :tool_ran
  end

  test "reviewer failure falls back to the dialog and fails without a client", ctx do
    Mimic.stub(Reviewer, :review, fn _, _, _ -> {:error, :timeout} end)
    id = start(ctx, 1)
    :ok = Session.prompt(id, "run")
    assert_receive %Yach.Event{type: :turn_finished}, 2_000
    assert [row] = results(id)
    assert row.message.metadata["status"] == "error"
    assert row.message.content =~ "no_client"
    refute_received :tool_ran
    {:ok, _} = Session.attach_client(id)
    :ok = Session.prompt(id, "retry")
    assert_receive %Yach.Event{type: :ui_request, data: request}, 2_000
    :ok = Session.ui_reply(id, request.request_id, {:ok, ["Allow once"]})
    assert_receive %Yach.Event{type: :turn_finished}, 2_000
    assert_received :tool_ran
  end

  test "protected files, forbids and baseline permits bypass the reviewer", ctx do
    Mimic.reject(Reviewer, :review, 3)
    File.write!(Path.join(ctx.cwd, "a"), "contents")

    File.write!(
      Path.join(ctx.cwd, ".yach/permissions.cedar"),
      ~s|forbid(principal, action, resource == Yach::Tool::"bash"); permit(principal, action, resource == Yach::Tool::"write");|
    )

    calls = [
      %Sycophant.ToolCall{
        id: "w",
        name: "write",
        arguments: %{"path" => ".yach/permissions.cedar", "content" => ""}
      },
      %Sycophant.ToolCall{id: "b", name: "bash", arguments: %{"command" => "ls"}},
      %Sycophant.ToolCall{id: "r", name: "read", arguments: %{"path" => "a"}}
    ]

    id = start(ctx, 3, calls)
    {:ok, _} = Session.attach_client(id)
    :ok = Session.prompt(id, "run")
    assert_receive %Yach.Event{type: :ui_request, data: request}, 2_000
    assert String.starts_with?(request.prompt, "Edit Yach control file?")
    assert Enum.map(request.options, & &1.label) == ["Allow once", "Deny"]
    :ok = Session.ui_reply(id, request.request_id, {:ok, ["Deny"]})
    assert_receive %Yach.Event{type: :turn_finished}, 2_000
    assert [_, denied, allowed] = results(id)
    assert denied.message.content =~ "project#policy0"
    assert allowed.message.content =~ "contents"
    refute_received :tool_ran
    refute_received %Yach.Event{type: :ui_request}
  end

  defp round_call(index, calls) do
    if calls,
      do: Enum.at(calls, index),
      else: %Sycophant.ToolCall{
        id: "c#{index}",
        name: "bash",
        arguments: %{"command" => to_string(index)}
      }
  end

  defp verdict(outcome),
    do: %{outcome: outcome, risk_level: "high", rationale: "review rationale"}

  defp results(id), do: Enum.filter(Session.history(id), &(&1.message.role == :tool_result))

  defp start(ctx, rounds, calls \\ nil) do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _ ->
      send(owner, :model_request)

      index =
        messages
        |> Enum.reverse()
        |> Enum.take_while(&(&1.role != :user))
        |> Enum.count(&(&1.role == :tool_result))

      tool_calls = if index < rounds, do: [round_call(index, calls)], else: []

      assistant = %Sycophant.Message{role: :assistant, content: "done", tool_calls: tool_calls}

      {:ok,
       %Sycophant.Response{
         model: model,
         text: "done",
         tool_calls: tool_calls,
         context: %Sycophant.Context{messages: messages ++ [assistant]}
       }}
    end)

    {:ok, id} = Sessions.start(model: "fake:m", cwd: ctx.cwd, mode: :auto)
    on_exit(fn -> Sessions.stop(id) end)
    :ok = Session.subscribe(id)
    id
  end
end
