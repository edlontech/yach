defmodule Yach.PanelsTest do
  use Yach.DataCase

  alias Yach.Panel
  alias Yach.Panels
  alias Yach.ProjectTrust

  @moduletag :tmp_dir

  defp structure(name, title) do
    {:ok, structure} =
      Panel.structure(%{
        "name" => name,
        "title" => title,
        "fields" => [%{"name" => "x", "type" => "text"}]
      })

    structure
  end

  test "define into global is listed everywhere, define into project needs trust and is listed only there",
       %{tmp_dir: cwd} do
    other = Path.join(cwd, "other")
    File.mkdir_p!(other)

    assert :ok = Panels.define(cwd, :global, structure("board", "Board"))

    assert {:error, "project not trusted; use scope global"} =
             Panels.define(cwd, :project, structure("mine", "Mine"))

    assert [%{structure: %{"name" => "board"}, scope: :global}] = Panels.list(cwd)

    :ok = ProjectTrust.grant(cwd)
    assert :ok = Panels.define(cwd, :project, structure("mine", "Mine"))

    assert [
             %{structure: %{"name" => "board"}, scope: :global},
             %{structure: %{"name" => "mine"}, scope: :project}
           ] =
             Panels.list(cwd)

    :ok = ProjectTrust.grant(other)
    assert [%{structure: %{"name" => "board"}}] = Panels.list(other)
  end

  test "a project structure shadows a global one with the same name in list and fetch",
       %{tmp_dir: cwd} do
    :ok = ProjectTrust.grant(cwd)
    :ok = Panels.define(cwd, :global, structure("board", "Global board"))
    :ok = Panels.define(cwd, :project, structure("board", "Project board"))

    assert [%{structure: %{"title" => "Project board"}, scope: :project}] = Panels.list(cwd)
    assert {:ok, %{"title" => "Project board"}} = Panels.fetch(cwd, "board")
  end

  test "ready plugins' structures are listed under <plugin>/<name> with their writers",
       %{tmp_dir: cwd} do
    manifest = %{
      "panels" => [
        %{
          "name" => "build",
          "title" => "Build",
          "instruction" => "",
          "writers" => "model",
          "fields" => [%{"name" => "state", "type" => "status"}]
        }
      ]
    }

    Mimic.stub(Yach.Plugins, :list, fn ^cwd ->
      [
        %{id: "ci", status: :ready, manifest: manifest},
        %{id: "off", status: :stopped, manifest: manifest}
      ]
    end)

    assert [%{scope: :plugin, structure: structure}] = Panels.list(cwd)
    assert %{"name" => "ci/build", "plugin" => "ci", "writers" => "model"} = structure
    assert {:ok, ^structure} = Panels.fetch(cwd, "ci/build")
    assert :error = Panels.fetch(cwd, "off/build")

    bad = %{"panels" => [%{"name" => "build", "title" => "", "fields" => []}]}
    assert {:error, "panel build: " <> _} = Panels.plugin_structures("ci", bad)
  end

  test "deleting a project structure leaves the same-named global structure", %{tmp_dir: cwd} do
    :ok = ProjectTrust.grant(cwd)
    :ok = Panels.define(cwd, :global, structure("board", "Global board"))
    :ok = Panels.define(cwd, :project, structure("board", "Project board"))

    assert :ok = Panels.delete(cwd, :project, "board")
    assert [%{scope: :global, structure: %{"title" => "Global board"}}] = Panels.list(cwd)
    assert {:error, _} = Panels.delete(cwd, :project, "board")
    assert :ok = Panels.delete(cwd, :global, "board")
    assert [] = Panels.list(cwd)
  end

  test "a stale project selection cannot delete a structure after trust is revoked", %{
    tmp_dir: cwd
  } do
    :ok = ProjectTrust.grant(cwd)
    :ok = Panels.define(cwd, :project, structure("board", "Project board"))
    :ok = ProjectTrust.revoke(cwd)

    assert {:error, _} = Panels.delete(cwd, :project, "board")

    :ok = ProjectTrust.grant(cwd)
    assert {:ok, %{"title" => "Project board"}} = Panels.fetch(cwd, "board")
  end

  test "fetch of an unknown name is :error", %{tmp_dir: cwd} do
    assert :error = Panels.fetch(cwd, "nope")
  end
end
