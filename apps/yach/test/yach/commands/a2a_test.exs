defmodule Yach.Commands.A2ATest do
  use Yach.DataCase, async: false

  @moduletag :tmp_dir
  @moduletag :capture_log

  alias Yach.A2A.Directory
  alias Yach.Commands.A2A
  alias Yach.Test.A2AAgent

  setup %{tmp_dir: tmp} do
    home = Path.join(tmp, "home")
    File.mkdir_p!(Path.join(home, ".yach"))
    Supervisor.terminate_child(Yach.Supervisor, Directory)
    {:ok, pid} = GenServer.start(Directory, [home: home], name: Directory)

    on_exit(fn ->
      if Process.alive?(pid), do: GenServer.stop(pid)
      Supervisor.restart_child(Yach.Supervisor, Directory)
    end)

    test_pid = self()
    Mimic.stub(Yach.UI, :notify, fn _context, text -> send(test_pid, {:notify, text}) end)
    %{home: home, context: %{cwd: tmp, source: "core"}}
  end

  defp write(home, agents),
    do: File.write!(Path.join(home, ".yach/a2a.exs"), "%{agents: [#{agents}]}")

  test "lists agents with their card or error and warnings", %{home: home, context: context} do
    agent = A2AAgent.start!(fn _ -> :hang end)
    broken = A2AAgent.start!(fn _ -> :hang end, card_status: 500)

    write(
      home,
      ~s|ok: [url: "#{agent.url}"], broken: [url: "#{broken.url}"], typo: [url: "#{agent.url}", nope: 1]|
    )

    :ok = Directory.reload(context.cwd)
    A2A.call("", context)

    assert_receive {:notify, text}, 5_000
    assert text =~ "ok (global): Test Agent, 1 skills"
    assert text =~ ~r/broken \(global\): .*HTTP 500/
    assert text =~ "  warning: typo: unknown keys :nope ignored"
  end

  test "says when no agents are declared, with the warnings that explain it", %{
    home: home,
    context: context
  } do
    :ok = Directory.reload(context.cwd)
    A2A.call("", context)
    assert_receive {:notify, "no A2A agents declared"}

    write(home, ~s|broken: [headers: %{}]|)
    :ok = Directory.reload(context.cwd)
    A2A.call("", context)
    assert_receive {:notify, text}
    assert text =~ "no A2A agents declared\n  warning: broken: url is required"
  end

  test "reload rereads the config and reports warnings", %{home: home, context: context} do
    write(home, ~s|typo: [url: "https://x", nope: 1]|)
    A2A.call("reload", context)
    assert_receive {:notify, text}
    assert text =~ "reload: ok"
    assert text =~ "  warning: typo: unknown keys :nope ignored"
  end

  test "unknown subcommands return the usage", %{context: context} do
    assert {:error, "usage: /a2a [reload | login <id> [<redirect-url>] | logout <id>]"} =
             A2A.call("fly", context)
  end
end
