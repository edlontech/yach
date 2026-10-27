defmodule Yach.Session.VCSTest do
  use Yach.DataCase
  use Mimic

  alias Yach.Session

  setup do
    Mimic.set_mimic_global()
    :ok
  end

  @tag :tmp_dir
  test "attaching a client publishes the vcs badge and exposes the snapshot", %{tmp_dir: cwd} do
    stub_vcs(cwd, "main", 2)

    id = start_session(cwd: cwd)
    {:ok, _client_id} = Session.attach_client(id)

    assert_segment("git main ±2", :yellow)
    assert %Yach.VCS{kind: :git, label: "main", changed: 2} = Session.vcs(id)
  end

  @tag :tmp_dir
  test "a session with no attached client does not poll", %{tmp_dir: cwd} do
    owner = self()

    Mimic.stub(Yach.VCS, :read, fn _cwd ->
      send(owner, :polled)
      %Yach.VCS{kind: :git, root: cwd, label: "main"}
    end)

    id = start_session(cwd: cwd)

    refute_receive :polled, 300
    assert Session.vcs(id) == nil
  end

  @tag :tmp_dir
  test "a finished turn refreshes the badge", %{tmp_dir: cwd} do
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    Mimic.stub(Yach.VCS, :read, fn _cwd ->
      n = Agent.get_and_update(counter, &{&1, &1 + 1})
      %Yach.VCS{kind: :git, root: cwd, label: "b#{n}"}
    end)

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      assistant = %Sycophant.Message{role: :assistant, content: "hi"}

      {:ok,
       %Sycophant.Response{
         model: model,
         text: "hi",
         tool_calls: [],
         finish_reason: :stop,
         usage: %Sycophant.Usage{input_tokens: 1, output_tokens: 1},
         context: %Sycophant.Context{messages: messages ++ [assistant]}
       }}
    end)

    id = start_session(cwd: cwd)
    {:ok, _client_id} = Session.attach_client(id)

    assert_segment("git b0", :green)
    assert :ok = Session.prompt(id, "hello")
    assert_segment("git b1", :green)
  end

  defp start_session(opts) do
    {:ok, id} = Yach.Sessions.start(Keyword.merge([model: "fake:m"], opts))
    on_exit(fn -> Yach.Sessions.stop(id) end)
    :ok = Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)
    id
  end

  defp stub_vcs(cwd, label, changed) do
    Mimic.stub(Yach.VCS, :read, fn _cwd ->
      %Yach.VCS{kind: :git, root: cwd, label: label, changed: changed}
    end)
  end

  defp assert_segment(text, color) do
    assert_receive %Yach.Event{
                     type: :ui_segment,
                     data: %{source: "core", key: "vcs", segment: segment}
                   },
                   2_000

    assert %{text: ^text, color: ^color, align: :left, priority: 95} = segment
  end
end
