defmodule Yach.Commands.SkillTest do
  use Yach.DataCase

  alias Yach.Session
  alias Yach.Sessions

  @moduletag :tmp_dir

  setup %{tmp_dir: cwd} do
    :ok = Yach.ProjectTrust.grant(cwd)
  end

  test "/skill lists name: description lines sorted by name", %{tmp_dir: cwd} do
    write_skill(cwd, "zeta", "last one")
    write_skill(cwd, "alpha", "first one")

    id = start_session(cwd)
    assert :ok = Session.command(id, "skill", "")
    assert_receive %Yach.Event{type: :ui_notify, data: %{text: text}}
    assert_receive %Yach.Event{type: :command_finished, data: %{name: "skill", result: :ok}}

    lines = String.split(text, "\n")

    assert Enum.find_index(lines, &(&1 == "alpha: first one")) <
             Enum.find_index(lines, &(&1 == "zeta: last one"))
  end

  test "/skill with an unknown name fails", %{tmp_dir: cwd} do
    id = start_session(cwd)
    assert :ok = Session.command(id, "skill", "nope")

    assert_receive %Yach.Event{
      type: :command_finished,
      data: %{name: "skill", result: {:error, %Yach.Error.Command.Failed{} = error}}
    }

    assert Exception.message(error) =~ "unknown skill: nope"
    refute_received %Yach.Event{type: :ui_notify}
  end

  defp start_session(cwd) do
    {:ok, id} = Sessions.start(model: "fake:m", cwd: cwd)
    on_exit(fn -> Sessions.stop(id) end)
    :ok = Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)
    id
  end

  defp write_skill(cwd, name, description) do
    dir = Path.join(cwd, ".yach/skills/#{name}")
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "SKILL.md"),
      "---\nname: #{name}\ndescription: #{description}\n---\nbody\n"
    )
  end
end
