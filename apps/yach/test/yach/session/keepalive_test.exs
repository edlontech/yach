defmodule Yach.Session.KeepaliveTest do
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Sessions
  alias Yach.Team

  @interval 100

  setup do
    Mimic.set_mimic_global()
    prompt_cache(keepalive_interval: @interval, keepalive_window: 280)
    :ok
  end

  defp prompt_cache(opts) do
    previous = Application.get_env(:yach, :prompt_cache)
    Application.put_env(:yach, :prompt_cache, opts)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:yach, :prompt_cache, previous),
        else: Application.delete_env(:yach, :prompt_cache)
    end)
  end

  # Turns reply "ok", or fail when the prompt is "fail". Pings are reported to
  # the test as `{:ping, pid, messages, opts}` and then handled by `ping`.
  defp stub_model(ping \\ &stream_then_hang/1) do
    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, opts ->
      content = List.last(messages).content

      cond do
        String.starts_with?(content, "Keepalive") ->
          send(owner, {:ping, self(), messages, opts})
          ping.(opts)

        content == "fail" ->
          send(owner, {:turn, messages, opts})
          {:error, %Sycophant.Error.Provider.RateLimited{}}

        true ->
          send(owner, {:turn, messages, opts})
          reply(model, messages)
      end
    end)
  end

  defp stream_then_hang(opts) do
    opts[:stream].(%Sycophant.StreamChunk{type: :text_delta, data: "O"})
    Process.sleep(:infinity)
  end

  defp reply(model, messages) do
    {:ok,
     %Sycophant.Response{
       model: model,
       text: "ok",
       finish_reason: :stop,
       usage: %Sycophant.Usage{input_tokens: 1, output_tokens: 1},
       context: %Sycophant.Context{messages: messages ++ [Sycophant.Message.assistant("ok")]}
     }}
  end

  defp start_session(opts \\ []) do
    {:ok, id} = Sessions.start(Keyword.merge([model: "fake:m"], opts))
    on_exit(fn -> Sessions.stop(id) end)
    Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)
    id
  end

  defp complete_turn(id, text \\ "hi") do
    :ok = Session.prompt(id, text)
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: outcome}}, 1_000
    outcome
  end

  defp usage_count, do: Yach.Repo.aggregate(Yach.Store.UsageRecord, :count)

  test "pings after a completed turn with the same prefix plus a keepalive message" do
    stub_model()
    id = start_session()

    assert complete_turn(id) == :completed
    assert_receive {:turn, turn_messages, turn_opts}
    assert_receive {:ping, _pid, ping_messages, ping_opts}, @interval * 3

    {prefix, [keepalive]} = Enum.split(ping_messages, -1)
    assert keepalive.role == :user and keepalive.content =~ ~r/^Keepalive \d+\. Reply with OK\.$/

    assert Enum.map(prefix, &{&1.role, &1.content}) ==
             Enum.map(turn_messages, &{&1.role, &1.content}) ++ [{:assistant, "ok"}]

    assert ping_opts[:tools] == turn_opts[:tools]
    assert ping_opts[:cache_key] == turn_opts[:cache_key]
    assert length(Session.history(id)) == 2
  end

  test "ping is aborted on first chunk" do
    stub_model()
    id = start_session()

    complete_turn(id)
    assert_receive {:ping, pid, _messages, _opts}, @interval * 3
    ref = Process.monitor(pid)

    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 1_000
    assert Session.status(id) == :idle
  end

  test "pings stop after the window" do
    stub_model()
    id = start_session()

    complete_turn(id)
    assert_receive {:ping, _, first, _}, @interval * 3
    assert_receive {:ping, _, second, _}, @interval * 3
    refute_receive {:ping, _, _, _}, @interval * 3

    # A repeated message would hit the previous ping's cache entry instead of
    # reading, and so refreshing, the turn's own entry.
    assert List.last(first).content != List.last(second).content
  end

  test "no ping after an errored or cancelled turn" do
    stub_model()
    id = start_session()

    assert complete_turn(id, "fail") == :error
    refute_receive {:ping, _, _, _}, @interval * 3
  end

  test "retention disables pings" do
    prompt_cache(keepalive_interval: @interval, keepalive_window: 280, retention: [fake: "1h"])
    stub_model()
    id = start_session()

    complete_turn(id)
    refute_receive {:ping, _, _, _}, @interval * 3
  end

  @tag :tmp_dir
  test "agent sessions are not pinged", %{tmp_dir: cwd} do
    File.mkdir_p!(Path.join(cwd, ".yach/agents"))
    File.write!(Path.join(cwd, ".yach/plugins.exs"), "%{plugins: []}")
    :ok = Yach.ProjectTrust.grant(cwd)

    File.write!(
      Path.join(cwd, ".yach/agents/scout.md"),
      "---\nname: scout\ndescription: The scout agent\n---\nYou are scout.\n"
    )

    prompt_cache(keepalive_interval: @interval, keepalive_window: 280)
    stub_model()
    {:ok, root} = Sessions.start(model: "fake:m", cwd: cwd)
    on_exit(fn -> Sessions.stop(root) end)
    # The root never completes a turn here, so any ping comes from the agent.
    {:ok, handle} = Team.spawn(root, "scout", "work")
    {:ok, [%{status: :done}]} = Team.wait(root, [handle], 5_000)

    refute_receive {:ping, _, _, _}, @interval * 3
  end

  test "prompt during an in-flight ping starts the turn" do
    stub_model(fn _opts -> receive(do: (:never -> :ok)) end)
    id = start_session()

    complete_turn(id)
    assert_receive {:ping, pid, _messages, _opts}, @interval * 3
    ref = Process.monitor(pid)

    assert complete_turn(id, "again") == :completed
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}

    assert [_, _, %{message: %{content: "again"}}, %{message: %{content: "ok"}}] =
             Session.history(id)

    server = Yach.Session.Registry.whereis({:server, id})
    send(server, {:keepalive_chunk, make_ref()})
    assert Session.status(id) == :idle
  end

  test "failed ping stops keepalive until the next turn" do
    stub_model(fn _opts -> {:error, %Sycophant.Error.Provider.RateLimited{}} end)
    id = start_session()

    complete_turn(id)
    assert_receive {:ping, _, _, _}, @interval * 3
    refute_receive {:ping, _, _, _}, @interval * 3

    complete_turn(id, "again")
    assert_receive {:ping, _, _, _}, @interval * 3
  end

  test "pings record no usage, even when the request completes" do
    stub_model(fn _opts -> reply("fake:m", [Sycophant.Message.user("x")]) end)
    id = start_session()

    complete_turn(id)
    count = usage_count()
    assert_receive {:ping, _, _, _}, @interval * 3
    assert_receive {:ping, _, _, _}, @interval * 3

    assert usage_count() == count
  end
end
