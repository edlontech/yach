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

  test "plugin structures discard manifest sources and actions" do
    board =
      structure("board", "Board")
      |> Map.put("source", %{"tool" => "test_status", "arguments" => %{}, "interval" => 30})
      |> Map.put("actions", [
        %{"name" => "refresh", "label" => "Refresh", "tool" => "test_status", "arguments" => %{}}
      ])

    assert {:ok, [%{"name" => "ci/board"} = panel]} =
             Panels.plugin_structures("ci", %{"panels" => [board]})

    refute Map.has_key?(panel, "source")
    refute Map.has_key?(panel, "actions")
  end

  for {label, source} <- [{"null", nil}, {"disallowed", %{"tool" => "codemode"}}] do
    test "plugin structures ignore a #{label} manifest source" do
      board = Map.put(structure("board", "Board"), "source", unquote(Macro.escape(source)))

      assert {:ok, [%{"name" => "ci/board"} = panel]} =
               Panels.plugin_structures("ci", %{"panels" => [board]})

      refute Map.has_key?(panel, "source")
    end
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

  test "a global structure's grant is specific to the project, even without trust", %{
    tmp_dir: cwd
  } do
    other = Path.join(cwd, "other")
    File.mkdir_p!(other)
    call = %{"tool" => "test_status", "arguments" => %{}}
    board = Map.put(structure("board", "Board"), "source", Map.put(call, "interval", 30))
    assert :ok = Panels.define(cwd, :global, board)

    refute Panels.granted?(cwd, "board", "source", call)
    assert :ok = Panels.grant(cwd, "board", "source", call)
    assert Panels.granted?(cwd, "board", "source", call)
    refute Panels.granted?(other, "board", "source", call)
  end

  test "grants are per kind and a redefinition keeps a call only under its own kind", %{
    tmp_dir: cwd
  } do
    call = %{"tool" => "test_status", "arguments" => %{}}
    action = Map.merge(call, %{"name" => "refresh", "label" => "Refresh"})
    board = structure("board", "Board")
    assert :ok = Panels.define(cwd, :global, Map.put(board, "actions", [action]))
    assert :ok = Panels.grant(cwd, "board", "action", call)
    assert Panels.granted?(cwd, "board", "action", call)
    refute Panels.granted?(cwd, "board", "source", call)

    assert :ok =
             Panels.define(cwd, :global, Map.put(board, "source", Map.put(call, "interval", 30)))

    refute Panels.granted?(cwd, "board", "action", call)
    refute Panels.granted?(cwd, "board", "source", call)
  end

  test "project redefinition keeps unchanged calls and removes stale grants only in that project",
       %{tmp_dir: cwd} do
    other = Path.join(cwd, "other")
    File.mkdir_p!(other)
    :ok = ProjectTrust.grant(cwd)
    old_call = %{"tool" => "test_status", "arguments" => %{"branch" => "main"}}
    new_call = %{old_call | "arguments" => %{"branch" => "dev"}}
    board = Map.put(structure("board", "Board"), "source", Map.put(old_call, "interval", 30))
    assert :ok = Panels.define(cwd, :project, board)
    assert :ok = Panels.grant(cwd, "board", "source", old_call)
    assert :ok = Panels.grant(other, "board", "source", old_call)

    assert :ok = Panels.define(cwd, :project, board)
    assert Panels.granted?(cwd, "board", "source", old_call)

    assert :ok =
             Panels.define(cwd, :project, %{board | "source" => Map.put(new_call, "interval", 30)})

    refute Panels.granted?(cwd, "board", "source", old_call)
    assert Panels.granted?(other, "board", "source", old_call)
  end

  test "global redefinition prunes stale grants in every project", %{tmp_dir: cwd} do
    other = Path.join(cwd, "other")
    File.mkdir_p!(other)
    call = %{"tool" => "test_status", "arguments" => %{}}
    board = structure("board", "Board")

    assert :ok =
             Panels.define(cwd, :global, Map.put(board, "source", Map.put(call, "interval", 30)))

    assert :ok = Panels.grant(cwd, "board", "source", call)
    assert :ok = Panels.grant(other, "board", "source", call)

    assert :ok = Panels.define(cwd, :global, board)
    refute Panels.granted?(cwd, "board", "source", call)
    refute Panels.granted?(other, "board", "source", call)
  end

  test "delete prunes the name's grants in the deleted scope", %{tmp_dir: cwd} do
    other = Path.join(cwd, "other")
    File.mkdir_p!(other)
    :ok = ProjectTrust.grant(cwd)
    call = %{"tool" => "test_status", "arguments" => %{}}
    board = Map.put(structure("board", "Board"), "source", Map.put(call, "interval", 30))
    assert :ok = Panels.define(cwd, :global, board)
    assert :ok = Panels.define(cwd, :project, board)
    assert :ok = Panels.grant(cwd, "board", "source", call)
    assert :ok = Panels.grant(other, "board", "source", call)

    assert :ok = Panels.delete(cwd, :project, "board")
    refute Panels.granted?(cwd, "board", "source", call)
    assert Panels.granted?(other, "board", "source", call)

    assert :ok = Panels.delete(cwd, :global, "board")
    refute Panels.granted?(other, "board", "source", call)
  end

  test "fetch returns stored source and actions only when set", %{tmp_dir: cwd} do
    board = structure("board", "Board")
    source = %{"tool" => "test_status", "arguments" => %{}, "interval" => 30}

    actions = [
      %{"name" => "refresh", "label" => "Refresh", "tool" => "test_status", "arguments" => %{}}
    ]

    assert :ok =
             Panels.define(
               cwd,
               :global,
               Map.merge(board, %{"source" => source, "actions" => actions})
             )

    assert {:ok, %{"source" => ^source, "actions" => ^actions}} = Panels.fetch(cwd, "board")

    assert :ok = Panels.define(cwd, :global, board)
    assert {:ok, fetched} = Panels.fetch(cwd, "board")
    refute Map.has_key?(fetched, "source")
    refute Map.has_key?(fetched, "actions")
  end

  test "fetch of an unknown name is :error", %{tmp_dir: cwd} do
    assert :error = Panels.fetch(cwd, "nope")
  end
end
