defmodule Yach.Commands.TeamTest do
  use ExUnit.Case, async: true
  use Mimic

  alias Yach.Commands.Team

  test "posts trimmed text as the operator and notifies success" do
    expect(Yach.Team, :post, fn "root", "heads up, rebasing main", [as: :operator] -> :ok end)
    expect(Yach.UI, :notify, fn %{session_id: "root"}, "posted to the team" -> :ok end)

    assert :ok = Team.call(" heads up, rebasing main ", %{session_id: "root"})
    assert Team.name() == "team"
    assert Team.description() == "post a message to the team channel"
  end

  test "returns post errors unchanged without notifying" do
    expect(Yach.Team, :post, fn "root", "hi", [as: :operator] ->
      {:error, "team unavailable"}
    end)

    reject(Yach.UI, :notify, 2)
    assert {:error, "team unavailable"} = Team.call("hi", %{session_id: "root"})
  end

  test "team is not reserved for the client" do
    refute "team" in Yach.Command.Registry.reserved()
  end

  test "blank text returns usage without posting" do
    reject(Yach.Team, :post, 3)

    for args <- ["", " \n\t "] do
      assert {:error, "usage: /team <text>"} = Team.call(args, %{session_id: "root"})
    end
  end
end

defmodule Yach.Commands.TeamSessionTest do
  use Yach.DataCase

  alias Yach.Event
  alias Yach.Session
  alias Yach.Sessions
  alias Yach.Team

  @moduletag :tmp_dir

  test "the operator post reaches the team without waking it", %{tmp_dir: cwd} do
    Mimic.set_mimic_global()
    File.mkdir_p!(Path.join(cwd, ".yach/agents"))
    File.write!(Path.join(cwd, ".yach/plugins.exs"), "%{plugins: []}")
    :ok = Yach.ProjectTrust.grant(cwd)

    File.write!(
      Path.join(cwd, ".yach/agents/engineer.md"),
      "---\nname: engineer\ndescription: The engineer agent\n---\nYou are engineer.\n"
    )

    owner = self()

    Mimic.stub(Sycophant, :generate_text, fn model, messages, _opts ->
      send(owner, {:request, messages})

      {:ok,
       %Sycophant.Response{
         model: model,
         text: "ok",
         finish_reason: :stop,
         usage: %Sycophant.Usage{input_tokens: 1, output_tokens: 1},
         context: %Sycophant.Context{messages: messages ++ [Sycophant.Message.assistant("ok")]}
       }}
    end)

    {:ok, root} = Sessions.start(model: "fake:m", cwd: cwd)
    on_exit(fn -> Sessions.stop(root) end)
    {:ok, "engineer-1"} = Team.spawn(root, "engineer", "work")
    engineer = Enum.find_value(Team.roster(root), &(&1.handle == "engineer-1" && &1.session_id))
    assert {:ok, [%{status: :done, text: text}]} = Team.wait(root, ["engineer-1"], 5_000)
    if String.starts_with?(text, "[already delivered]"), do: read_result(root)
    wait_until_idle(engineer)
    flush_requests()
    for id <- [root, engineer], do: :ok = Session.subscribe(id)

    assert :ok = Session.command(root, "team", "hi")
    refute_receive %Event{type: :turn_started}, 300
    assert Session.status(engineer) == :idle

    assert :ok = Session.command(engineer, "team", "from teammate")
    refute_receive %Event{type: :turn_started}, 300

    for id <- [engineer, root] do
      :ok = Session.prompt(id, "next")
      assert_receive {:request, messages}
      assert Enum.any?(messages, &(&1.content == "[team post from operator]\nhi"))
      assert Enum.any?(messages, &(&1.content == "[team post from operator]\nfrom teammate"))
      assert_receive %Event{type: :turn_finished, session_id: ^id}
      wait_until_idle(id)
    end
  end

  # A result reported before the wait registered starts a turn in the root.
  defp read_result(root, tries \\ 150) do
    cond do
      Enum.any?(Session.history(root), &(&1.message.metadata["agent_result"] != nil)) and
          Session.status(root) == :idle ->
        :ok

      tries == 0 ->
        flunk("the root never read the result")

      true ->
        Process.sleep(20)
        read_result(root, tries - 1)
    end
  end

  defp flush_requests do
    receive do
      {:request, _messages} -> flush_requests()
    after
      0 -> :ok
    end
  end

  defp wait_until_idle(id, tries \\ 150) do
    cond do
      Session.status(id) == :idle ->
        :ok

      tries == 0 ->
        flunk("session never became idle")

      true ->
        Process.sleep(20)
        wait_until_idle(id, tries - 1)
    end
  end
end
