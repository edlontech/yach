defmodule Yach.TeamMessagesTest do
  use Yach.DataCase

  alias Yach.Event
  alias Yach.Session
  alias Yach.Sessions
  alias Yach.Team

  @moduletag :tmp_dir

  setup %{tmp_dir: cwd} do
    Mimic.set_mimic_global()
    File.mkdir_p!(Path.join(cwd, ".yach/agents"))
    File.write!(Path.join(cwd, ".yach/plugins.exs"), "%{plugins: []}")
    :ok = Yach.ProjectTrust.grant(cwd)

    File.write!(
      Path.join(cwd, ".yach/agents/engineer.md"),
      "---\nname: engineer\ndescription: The engineer agent\nallowed_subagents: scout\n---\nYou are engineer.\n"
    )

    File.write!(
      Path.join(cwd, ".yach/agents/scout.md"),
      "---\nname: scout\ndescription: The scout agent\n---\nYou are scout.\n"
    )

    {:ok, root} = Sessions.start(model: "fake:m", cwd: cwd)
    on_exit(fn -> Sessions.stop(root) end)
    %{root: root}
  end

  # Requests whose last message ends with "block" wait for `:go`.
  defp stub_model(answer \\ fn _last -> :ok end) do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      last = List.last(messages)

      if is_binary(last.content) and String.ends_with?(last.content, "block") do
        send(owner, {:blocked, self()})
        receive do: (:go -> :ok)
      end

      answer.(last)

      {:ok,
       %Sycophant.Response{
         model: model,
         text: "ok",
         finish_reason: :stop,
         usage: %Sycophant.Usage{input_tokens: 1, output_tokens: 1},
         context: %Sycophant.Context{messages: messages ++ [Sycophant.Message.assistant("ok")]}
       }}
    end)
  end

  defp spawn_settled(root, caller, agent) do
    {:ok, handle} = Team.spawn(caller, agent, "work")
    id = child_id(root, handle)
    {:ok, [%{status: :done, text: text}]} = Team.wait(caller, [handle], 5_000)
    if String.starts_with?(text, "[already delivered]"), do: read_result(caller, handle)
    wait_until(fn -> Session.status(id) == :idle end)
    id
  end

  # A result reported before the wait registered starts a turn in the caller.
  defp read_result(caller, handle) do
    wait_until(fn ->
      Enum.any?(
        Session.history(caller),
        &(&1.message.metadata["agent_result"]["handle"] == handle)
      ) and
        Session.status(caller) == :idle
    end)
  end

  defp child_id(root, handle),
    do: Enum.find_value(Team.roster(root), &(&1.handle == handle && &1.session_id))

  defp notices(id) do
    for row <- Session.history(id),
        meta = row.message.metadata["agent_message"],
        do: {row.message.content, meta}
  end

  defp settle(root) do
    wait_until(fn ->
      Enum.all?(Team.roster(root), &(&1.status in [:idle, :stopped])) and
        Session.status(root) == :idle
    end)
  end

  defp wait_until(check, tries \\ 150) do
    cond do
      check.() ->
        :ok

      tries == 0 ->
        flunk("condition never held")

      true ->
        Process.sleep(20)
        wait_until(check, tries - 1)
    end
  end

  test "wakes an idle agent with a direct message", %{root: root} do
    stub_model()
    engineer = spawn_settled(root, root, "engineer")
    :ok = Session.subscribe(engineer)

    assert :ok = Team.send(root, "engineer-1", "hi")

    assert_receive %Event{type: :turn_started, session_id: ^engineer}
    assert_receive %Event{type: :turn_finished, session_id: ^engineer}

    assert [{"[message from root]\nhi", %{"from" => "root", "hop" => 1, "channel" => false}}] =
             notices(engineer)

    settle(root)
  end

  test "cuts a ping-pong at six hops", %{root: root} do
    owner = self()
    stub_model()
    one = spawn_settled(root, root, "engineer")
    two = spawn_settled(root, root, "engineer")
    peers = %{"engineer-1" => {two, "engineer-1"}, "engineer-2" => {one, "engineer-2"}}

    stub_model(fn last ->
      with %{"agent_message" => %{"from" => from, "hop" => hop}} <- last.metadata do
        {sender, to} = Map.fetch!(peers, from)
        send(owner, {:ponged, hop, Team.send(sender, to, "pong")})
      end
    end)

    :ok = Session.subscribe(one)
    :ok = Session.subscribe(two)
    assert :ok = Team.send(one, "engineer-2", "ping")

    for hop <- 1..5, do: assert_receive({:ponged, ^hop, :ok})
    assert_receive {:ponged, 6, {:error, "loop guard: 7 hops"}}
    for _turn <- 1..6, do: assert_receive(%Event{type: :turn_started})
    refute_receive %Event{type: :turn_started}, 300
  end

  test "carries a hop delivered during a finishing turn", %{root: root} do
    stub_model()
    {:ok, "engineer-1"} = Team.spawn(root, "engineer", "block")
    assert_receive {:blocked, first}
    one = child_id(root, "engineer-1")
    two = spawn_settled(root, root, "engineer")
    :ok = Session.subscribe(one)

    assert :ok = Team.send(root, "engineer-2", "block")
    assert_receive {:blocked, second}
    assert :ok = Team.send(two, "root", "block")
    assert_receive {:blocked, third}
    assert :ok = Team.send(root, "engineer-1", "hop three block")

    send(first, :go)
    assert_receive %Event{type: :turn_finished, session_id: ^one}
    assert_receive %Event{type: :turn_started, session_id: ^one}
    assert_receive {:blocked, fourth}
    assert :ok = Team.send(one, "engineer-2", "hop four")

    for pid <- [second, third, fourth], do: send(pid, :go)

    wait_until(fn ->
      Enum.any?(notices(two), &match?({"[message from engineer-1]" <> _, _}, &1))
    end)

    assert {_, %{"hop" => 4}} = List.last(notices(two))
    settle(root)
  end

  test "operator turns start at hop 0", %{root: root} do
    owner = self()
    stub_model()
    engineer = spawn_settled(root, root, "engineer")
    scout = spawn_settled(root, engineer, "scout")
    true_call = %Sycophant.ToolCall{id: "t", name: "bash", arguments: %{"command" => "true"}}

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      last = List.last(messages)

      calls =
        cond do
          last.content == "tool block" ->
            send(owner, {:blocked, self()})
            receive do: (:go -> [true_call])

          last.content == "block" ->
            send(owner, {:blocked, self()})
            receive do: (:go -> [])

          match?(%{"agent_message" => %{"from" => "root"}}, last.metadata) ->
            :ok = Team.send(scout, "root", "reply")
            []

          true ->
            []
        end

      assistant = %Sycophant.Message{role: :assistant, content: "ok", tool_calls: calls}

      {:ok,
       %Sycophant.Response{
         model: model,
         text: "ok",
         tool_calls: calls,
         finish_reason: if(calls == [], do: :stop, else: :tool_use),
         usage: %Sycophant.Usage{input_tokens: 1, output_tokens: 1},
         context: %Sycophant.Context{messages: messages ++ [assistant]}
       }}
    end)

    for id <- [root, scout], do: :ok = Session.subscribe(id)
    :ok = Session.prompt(root, "tool block")
    assert_receive %Event{type: :turn_started, session_id: ^root}
    assert_receive {:blocked, request}
    assert :ok = Team.send(root, "scout-1", "ping")
    assert_receive %Event{type: :turn_finished, session_id: ^scout}
    send(request, :go)
    assert_receive %Event{type: :turn_finished, session_id: ^root}
    refute_receive %Event{type: :turn_started, session_id: ^root}, 300
    assert [{"[message from scout-1]\nreply", %{"hop" => 2}}] = notices(root)

    :ok = Session.prompt(root, "block")
    assert_receive {:blocked, request}
    assert :ok = Team.send(root, "scout-1", "again")
    send(request, :go)
    wait_until(fn -> length(notices(scout)) == 2 end)
    assert {"[message from root]\nagain", %{"hop" => 1}} = List.last(notices(scout))
    settle(root)
  end

  test "limits sends per turn", %{root: root} do
    stub_model()
    idle = spawn_settled(root, root, "engineer")
    {:ok, "engineer-2"} = Team.spawn(root, "engineer", "block")
    assert_receive {:blocked, request}
    busy = child_id(root, "engineer-2")

    for n <- 1..4, do: assert(:ok = Team.send(busy, "engineer-1", "note #{n}"))
    assert :ok = Team.post(busy, "status")
    assert {:error, "loop guard: send limit"} = Team.send(busy, "engineer-1", "sixth")
    assert {:error, "loop guard: send limit"} = Team.post(busy, "sixth")

    send(request, :go)
    assert {:ok, [%{status: :done}]} = Team.wait(root, ["engineer-2"], 5_000)
    assert :ok = Team.send(busy, "engineer-1", "next turn")
    wait_until(fn -> length(notices(idle)) == 6 end)
    settle(root)
  end

  test "posts do not wake idle agents", %{root: root} do
    stub_model()
    one = spawn_settled(root, root, "engineer")
    two = spawn_settled(root, root, "engineer")
    for id <- [root, one, two], do: :ok = Session.subscribe(id)

    assert :ok = Team.post(one, "status")
    refute_receive %Event{type: :turn_started}, 300

    for id <- [root, one, two] do
      :ok = Session.prompt(id, "next")
      assert_receive %Event{type: :turn_finished, session_id: ^id}
    end

    post =
      {"[team post from engineer-1]\nstatus",
       %{"from" => "engineer-1", "hop" => 1, "channel" => true}}

    assert notices(root) == [post]
    assert notices(two) == [post]
    assert notices(one) == []
  end

  test "posts as the operator", %{root: root} do
    stub_model()
    one = spawn_settled(root, root, "engineer")
    two = spawn_settled(root, root, "engineer")
    for id <- [root, one, two], do: :ok = Session.subscribe(id)

    for _ <- 1..6, do: assert(:ok = Team.post(root, "heads up", as: :operator))
    assert :ok = Team.post(root, "status")
    refute_receive %Event{type: :turn_started}, 300

    for id <- [root, one, two] do
      :ok = Session.prompt(id, "next")
      assert_receive %Event{type: :turn_finished, session_id: ^id}

      operator =
        {"[team post from operator]\nheads up",
         %{"from" => "operator", "hop" => 0, "channel" => true}}

      assert Enum.count(notices(id), &(&1 == operator)) == 6
    end

    assert {"[team post from root]\nstatus", %{"hop" => 1}} = List.last(notices(two))
  end

  test "rejects undeliverable messages", %{root: root} do
    stub_model()
    one = spawn_settled(root, root, "engineer")
    spawn_settled(root, root, "engineer")
    assert :ok = Team.stop(root, "engineer-2")
    {:ok, "engineer-3"} = Team.spawn(root, "engineer", "block")
    assert_receive {:blocked, request}
    three = child_id(root, "engineer-3")

    assert {:error, "unknown agent ghost"} = Team.send(three, "ghost", "hi")
    assert {:error, "engineer-2 is not running"} = Team.send(three, "engineer-2", "hi")
    assert {:error, "cannot message yourself"} = Team.send(three, "engineer-3", "hi")
    assert {:error, "root has no parent"} = Team.send(root, :parent, "hi")
    assert {:error, "empty message"} = Team.send(three, "engineer-1", " \n")
    assert {:error, "empty message"} = Team.post(three, "")

    for n <- 1..5, do: assert(:ok = Team.send(three, "engineer-1", "note #{n}"))
    wait_until(fn -> length(notices(one)) == 5 end)
    assert Enum.all?(notices(one), &match?({"[message from engineer-3]\nnote " <> _, _}, &1))
    send(request, :go)
    settle(root)
    assert notices(root) == []
    assert notices(three) == []
  end

  test "a follow-up reports back", %{root: root} do
    stub_model()
    one = spawn_settled(root, root, "engineer")
    two = spawn_settled(root, root, "engineer")
    :ok = Session.subscribe(root)

    assert :ok = Team.send(root, "engineer-1", "one more thing block")
    assert_receive {:blocked, request}
    waiter = Task.async(fn -> Team.wait(root, ["engineer-1"], 5_000) end)

    wait_until(fn ->
      :sys.get_state(Yach.Session.Registry.whereis({:team, root})).waiters != %{}
    end)

    send(request, :go)
    assert {:ok, [%{handle: "engineer-1", status: :done, text: "ok"}]} = Task.await(waiter)

    assert :ok = Team.send(root, "engineer-1", "and another")
    assert_receive %Event{type: :turn_started, session_id: ^root}
    assert_receive %Event{type: :turn_finished, session_id: ^root}
    assert [_] = Enum.filter(Session.history(root), &(&1.message.metadata["agent_result"] != nil))

    :ok = Session.subscribe(one)
    assert :ok = Team.send(two, "engineer-1", "from a sibling")
    assert_receive %Event{type: :turn_finished, session_id: ^one}
    refute_receive %Event{type: :turn_started, session_id: ^root}, 300
    settle(root)
  end

  test "routes to the parent and to the root from any depth", %{root: root} do
    stub_model()
    one = spawn_settled(root, root, "engineer")
    scout = spawn_settled(root, one, "scout")

    assert :ok = Team.send(scout, :parent, "up")
    assert :ok = Team.send(scout, "root", "top")
    wait_until(fn -> notices(one) != [] and notices(root) != [] end)
    assert [{"[message from scout-1]\nup", %{"hop" => 1}}] = notices(one)
    assert [{"[message from scout-1]\ntop", %{"hop" => 1}}] = notices(root)
    settle(root)
  end
end
