defmodule YachTui.PluginCLITest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias YachTui.PluginCLI

  defmodule FakePlugins do
    @moduledoc false
    def reload(_cwd), do: :ok
    def subscribe(_cwd), do: :ok
    def install(_cwd, _opts), do: Process.get(:install)
    def update(_cwd, id, _opts), do: Process.get(:update, {:ok, [{id, :ok}]})
    def list(_cwd), do: Process.get(:list, [])
  end

  defmodule FakeTrust do
    @moduledoc false
    def trusted?(_cwd), do: false

    def grant(cwd) do
      send(self(), {:granted, cwd})
      :ok
    end
  end

  @moduletag :tmp_dir

  test "install prints one line per plugin and fails when any failed", %{tmp_dir: cwd} do
    Process.put(:install, {:ok, [{"a", :ok}, {"b", {:error, {:compile, "boom"}}}]})
    {result, output} = run(["install"], cwd)

    assert {:error, _} = result
    assert output =~ "a: installed"
    assert output =~ "b: failed at compile: boom"
  end

  test "update builds one plugin", %{tmp_dir: cwd} do
    assert {:ok, "a: installed\n"} == run(["update", "a"], cwd)
  end

  test "update of an undeclared plugin fails", %{tmp_dir: cwd} do
    Process.put(:update, {:error, :unknown_plugin})
    assert {{:error, "plugins: no such plugin is declared"}, ""} = run(["update", "typo"], cwd)
  end

  test "list prints each plugin with its scope and status", %{tmp_dir: cwd} do
    Process.put(:list, [%{id: "a", scope: :global, status: :ready, reason: nil}])
    {:ok, output} = run(["list"], cwd)
    assert output =~ "a (global): ready"
  end

  test "an untrusted project config asks before granting trust", %{tmp_dir: cwd} do
    File.mkdir_p!(Path.join(cwd, ".yach"))
    File.write!(Path.join(cwd, ".yach/plugins.exs"), "%{plugins: []}")

    {:ok, output} = run(["list"], cwd, gets: fn _prompt -> "Y\n" end)
    assert_received {:granted, ^cwd}
    refute output =~ "Skipping"

    {:ok, output} = run(["list"], cwd, gets: fn _prompt -> "n\n" end)
    refute_received {:granted, _}
    assert output =~ "Skipping project plugins."
  end

  test "an unknown subcommand returns the usage", %{tmp_dir: cwd} do
    assert {{:error, "usage: " <> _}, _output} = run(["bogus"], cwd)
  end

  defp run(argv, cwd, opts \\ []) do
    opts = Keyword.merge([plugins: FakePlugins, trust: FakeTrust, into: ""], opts)

    {result, output} =
      with_io(fn -> PluginCLI.main(argv ++ ["--cwd", cwd], opts) end)

    case result do
      :ok -> {:ok, output}
      error -> {error, output}
    end
  end
end
