defmodule Yach.Session.BudgetTest do
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Sessions
  alias Yach.Store

  @moduletag :tmp_dir

  @wrap_up "nearly out: finish, or report done / remaining / needs"

  setup %{tmp_dir: cwd} do
    Mimic.set_mimic_global()
    File.mkdir_p!(Path.join(cwd, ".yach"))
    File.write!(Path.join(cwd, ".yach/plugins.exs"), "%{plugins: []}")
    :ok = Yach.ProjectTrust.grant(cwd)
    owner = self()

    Mimic.stub(Yach.Tools.Bash, :call, fn %{"command" => command}, _ ->
      send(owner, {:bash, command})
      {:ok, command}
    end)

    %{cwd: cwd}
  end

  test "decorates each step and forces a final answer", ctx do
    script(fn n, opts -> if opts[:tool_choice] == :none, do: [], else: [bash(n)] end)
    child = start_child(start_root(ctx), max_turns: 5)
    :ok = Session.prompt(child.id, "work")

    lines =
      Enum.map(1..3, &"step #{&1} of 5") ++
        ["step 4 of 5, #{@wrap_up}", "final step 5 of 5, tools disabled: report now"]

    requests =
      lines
      |> Enum.with_index(1)
      |> Enum.map(fn {line, n} -> assert_step(n, line, if(n == 5, do: :none)) end)

    for [previous, next] <- Enum.chunk_every(requests, 2, 1, :discard),
        do: assert(starts_with?(next, previous))

    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :budget_exhausted}}, 2_000
    history = Session.history(child.id)
    assert List.last(history).message.content == "done"

    assert for(%{message: %{metadata: %{"budget" => true}} = m} <- history, do: m.content) ==
             lines

    :ok = Session.prompt(child.id, "again")
    assert_step(1, "step 1 of 5", nil)
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :budget_exhausted}}, 2_000

    settle_session(child.id)
  end

  test "fails tool calls returned on the final step", ctx do
    script(fn n, _opts -> [bash(n)] end)
    child = start_child(start_root(ctx), max_turns: 2)
    :ok = Session.prompt(child.id, "work")

    assert_step(1, "step 1 of 2, #{@wrap_up}", nil)
    assert_step(2, "final step 2 of 2, tools disabled: report now", :none)
    assert_receive {:bash, "echo 1"}, 2_000

    assert_receive %Yach.Event{
                     type: :tool_call_finished,
                     data: %{tool_call: %{id: "c2"}, result: {:error, error}}
                   },
                   2_000

    assert Exception.message(error) =~ "budget exhausted"
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :budget_exhausted}}, 2_000
    refute_received {:bash, "echo 2"}
    refute_received {:request, _, _}
    assert %{role: :tool_result} = List.last(Session.history(child.id)).message
    settle_session(child.id)
  end

  test "budget_warning moves the wrap-up line", ctx do
    script(fn n, opts -> if opts[:tool_choice] == :none, do: [], else: [bash(n)] end)
    child = start_child(start_root(ctx), max_turns: 4, budget_warning: 0.5)
    :ok = Session.prompt(child.id, "work")

    assert_step(1, "step 1 of 4", nil)
    assert_step(2, "step 2 of 4, #{@wrap_up}", nil)
    assert_step(3, "step 3 of 4, #{@wrap_up}", nil)
    assert_step(4, "final step 4 of 4, tools disabled: report now", :none)
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :budget_exhausted}}, 2_000
    settle_session(child.id)
  end

  test "an overflow retry on the final step never counts past the budget", ctx do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, opts ->
      cond do
        List.last(messages).content =~ "Write a markdown summary" ->
          text = "SUMMARY"
          assistant = Sycophant.Message.assistant(text)
          context = %Sycophant.Context{messages: messages ++ [assistant]}
          {:ok, %Sycophant.Response{model: model, text: text, context: context}}

        Enum.any?(messages, &(is_binary(&1.content) and &1.content =~ "<summary>")) ->
          send(owner, {:request, messages, opts})
          assistant = Sycophant.Message.assistant("done")
          context = %Sycophant.Context{messages: messages ++ [assistant]}
          {:ok, %Sycophant.Response{model: model, text: "done", context: context}}

        true ->
          send(owner, {:request, messages, opts})

          {:error, %Sycophant.Error.Provider.BadRequest{status: 400, body: "prompt is too long"}}
      end
    end)

    child = start_child(start_root(ctx), max_turns: 1)
    :ok = Session.prompt(child.id, "work")

    assert_step(1, "final step 1 of 1, tools disabled: report now", :none)
    retry = assert_step(2, "final step 1 of 1, tools disabled: report now", :none)
    assert Enum.count(retry, &budget?/1) == 1
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 2_000
    settle_session(child.id)
  end

  test "agents without max_turns and roots send no budget line", ctx do
    script(fn n, _opts -> if n == 1, do: [bash(n)], else: [] end)
    root = start_root(ctx)
    child = start_child(root, [])
    :ok = Session.prompt(child.id, "work")

    for _ <- 1..2 do
      assert_receive {:request, messages, opts}, 2_000
      refute Keyword.has_key?(opts, :tool_choice)
      refute Enum.any?(messages, &budget?/1)
    end

    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 2_000

    :ok = Session.prompt(root.id, "hi")
    assert_receive {:request, messages, opts}, 2_000
    refute Keyword.has_key?(opts, :tool_choice)
    assert List.last(messages).content == "hi"
    assert_receive %Yach.Event{type: :turn_finished}, 2_000
  end

  test "a meter row follows tool results once context passes half the threshold", ctx do
    owner = self()
    counter = :counters.new(1, [])

    Mimic.stub(Sycophant, :generate_text, fn model, messages, opts ->
      :counters.add(counter, 1, 1)
      n = :counters.get(counter, 1)
      send(owner, {:request, messages, opts})
      calls = if n <= 2, do: [bash(n)], else: []
      assistant = %Sycophant.Message{role: :assistant, content: "done", tool_calls: calls}
      input = if n == 1, do: 1_000, else: 60_000

      {:ok,
       %Sycophant.Response{
         model: model,
         text: "done",
         tool_calls: calls,
         usage: %Sycophant.Usage{input_tokens: input, output_tokens: 500},
         context: %Sycophant.Context{messages: messages ++ [assistant]}
       }}
    end)

    {:ok, id} = Sessions.start(model: "openai:gpt-4o-mini", cwd: ctx.cwd, mode: :yolo)
    on_exit(fn -> Sessions.stop(id) end)
    :ok = Session.subscribe(id)
    :ok = Session.prompt(id, "work")

    assert_receive {:request, first, _}, 2_000
    assert List.last(first).content == "work"
    assert_receive {:request, second, _}, 2_000
    assert %{role: :tool_result} = List.last(second)
    assert_receive {:request, third, _}, 2_000
    meter = "context: 61k of 128k tokens (47%), compaction at 80%"
    assert %{role: :user, content: ^meter} = List.last(third)
    assert starts_with?(third, second)
    assert_receive %Yach.Event{type: :turn_finished}, 2_000

    rows = for %{message: %{metadata: %{"meter" => true}}} = row <- Session.history(id), do: row
    assert [%{message: %{content: ^meter}}] = rows
  end

  defp assert_step(n, line, tool_choice) do
    assert_receive {:request, messages, opts}, 2_000, "missing request #{n}"
    assert %{role: :user, content: ^line} = List.last(messages)
    assert opts[:tool_choice] == tool_choice
    messages
  end

  defp starts_with?(messages, prefix), do: Enum.take(messages, length(prefix)) == prefix

  defp budget?(%Sycophant.Message{role: :user, content: content}) when is_binary(content),
    do: content =~ ~r/^(final )?step \d+ of \d+/

  defp budget?(_message), do: false

  defp bash(n),
    do: %Sycophant.ToolCall{id: "c#{n}", name: "bash", arguments: %{"command" => "echo #{n}"}}

  defp script(respond) do
    owner = self()
    counter = :counters.new(1, [])

    Mimic.stub(Sycophant, :generate_text, fn model, messages, opts ->
      :counters.add(counter, 1, 1)
      send(owner, {:request, messages, opts})
      calls = respond.(:counters.get(counter, 1), opts)
      assistant = %Sycophant.Message{role: :assistant, content: "done", tool_calls: calls}

      {:ok,
       %Sycophant.Response{
         model: model,
         text: "done",
         tool_calls: calls,
         context: %Sycophant.Context{messages: messages ++ [assistant]}
       }}
    end)
  end

  defp start_root(ctx) do
    {:ok, id} = Sessions.start(model: "fake:m", cwd: ctx.cwd, mode: :yolo)
    on_exit(fn -> Sessions.stop(id) end)
    :ok = Session.subscribe(id)
    {:ok, _} = Session.attach_client(id)
    {:ok, root} = Store.fetch_session(id)
    root
  end

  defp start_child(parent, fields) do
    agent =
      struct!(
        %Yach.Agent{name: "worker", description: "Works", body: "You work.", tools: ["*"]},
        fields
      )

    {:ok, id} =
      Sessions.start_agent(%{parent: parent, agent: agent, handle: "worker-1", context: :fresh})

    on_exit(fn -> Sessions.stop(id) end)
    :ok = Session.subscribe(id)
    {:ok, child} = Store.fetch_session(id)
    child
  end
end
