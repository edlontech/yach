defmodule Yach.ToolchainTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias Yach.Toolchain

  test "ensure_root/1 builds an idempotent toolchain root under the home", %{tmp_dir: home} do
    assert {:ok, root} = Toolchain.ensure_root(home)
    assert root == Toolchain.root(home)
    assert String.starts_with?(root, Path.join(home, ".yach/toolchain/"))
    assert [_] = Path.wildcard(Path.join(root, "lib/elixir*"))
    assert [_] = Path.wildcard(Path.join(root, "lib/mix*"))
    assert [_] = Path.wildcard(Path.join(root, "lib/ex_unit*"))
    assert File.exists?(Path.join(root, "bin/start_clean.boot"))
    assert [_] = Path.wildcard(Path.join(root, "erts-*"))
    refute File.exists?(Path.join(root, "lib/yach"))
    assert {:ok, ^root} = Toolchain.ensure_root(home)

    stale = Path.join(root, "bin")
    File.rm!(stale)
    File.ln_s!(home, stale)
    assert {:ok, ^root} = Toolchain.ensure_root(home)
    assert File.exists?(Path.join(root, "bin/start_clean.boot"))
  end

  test "env/1 points the child at the root and scrubs the host toolchain", %{tmp_dir: home} do
    env = Map.new(Toolchain.env(home))
    assert env["ERL_ROOTDIR"] == Toolchain.root(home)
    assert env["MIX_HOME"] == Path.join(home, ".yach/mix")
    assert env["HOME"] == home
    assert env["ERL_LIBS"] == nil
    assert env["MIX_ARCHIVES"] == nil
    assert String.starts_with?(env["PATH"], Toolchain.erts_bin())
  end

  test "mix/3 runs Mix in a child VM with the bundled toolchain", %{tmp_dir: home} do
    assert {:ok, output} = Toolchain.mix(home, ["help", "compile"], home: home)
    assert output =~ "mix compile"
    assert {:error, {status, output}} = Toolchain.mix(home, ["no.such.task"], home: home)
    assert status != 0
    assert output =~ "no.such.task"
  end

  @tag :tmp_dir
  test "mix/3 closes stdin so a task waiting for input finishes", %{tmp_dir: home} do
    project = Path.join(home, "scratch")
    File.mkdir_p!(project)

    File.write!(Path.join(project, "mix.exs"), """
    defmodule Scratch.MixProject do
      use Mix.Project

      def project, do: [app: :scratch, version: "0.0.0"]
      def application, do: []
    end
    """)

    task =
      Task.async(fn ->
        Toolchain.mix(project, ["run", "-e", ~s{IO.inspect(IO.gets("prompt: "))}], home: home)
      end)

    assert {:ok, output} = Task.await(task, 30_000)
    assert output =~ "prompt: :eof"
  end
end
