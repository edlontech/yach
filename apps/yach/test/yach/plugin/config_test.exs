defmodule Yach.Plugin.ConfigTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias Yach.Plugin.Config

  defp write(tmp, body) do
    path = Path.join(tmp, "plugins.exs")
    File.write!(path, body)
    path
  end

  test "returns declarations with verbatim dep tuples, stripped yach keys and resolved paths",
       %{tmp_dir: tmp} do
    path = write(tmp, ~s|%{plugins: [{:a, "~> 1.0"}, {:b, path: "../b", disable_hooks: ["x"]}]}|)

    assert {:ok, %{safety: true, plugins: [a, b]}} = Config.load(path)
    assert a == %{id: "a", dep: {:a, "~> 1.0"}, disable_hooks: []}
    assert b == %{id: "b", dep: {:b, path: Path.expand("../b", tmp)}, disable_hooks: ["x"]}
  end

  test "safety can be turned off and a missing file is the empty config", %{tmp_dir: tmp} do
    assert Config.load(write(tmp, "%{plugins: [], safety: false}")) ==
             {:ok, %{safety: false, plugins: []}}

    assert Config.load(Path.join(tmp, "nope.exs")) == {:ok, %{safety: true, plugins: []}}
  end

  test "rejects duplicates, credential urls, unknown keys and the wrong shape", %{tmp_dir: tmp} do
    assert {:error, "duplicate plugin id a" <> _} =
             Config.load(write(tmp, ~s|%{plugins: [{:a, "~> 1.0"}, {:a, "~> 2.0"}]}|))

    assert {:error, "credentials in source URL for a" <> _} =
             Config.load(write(tmp, ~s|%{plugins: [{:a, git: "https://u:p@host/r.git"}]}|))

    assert {:error, "credentials in source URL for a" <> _} =
             Config.load(write(tmp, ~s|%{plugins: [{:a, git: "https://ghp_x@host/r.git"}]}|))

    assert {:ok, %{plugins: [_]}} =
             Config.load(write(tmp, ~s|%{plugins: [{:a, git: "ssh://git@host/r.git"}]}|))

    assert {:error, "unknown config keys" <> _} =
             Config.load(write(tmp, "%{plugins: [], x: 1}"))

    assert {:error, _} = Config.load(write(tmp, ~s|[{:a, "~> 1.0"}]|))
    assert {:error, _} = Config.load(write(tmp, ~s|%{plugins: [{"a", "~> 1.0"}]}|))
  end

  test "the file is data: code in it is refused and never runs", %{tmp_dir: tmp} do
    marker = Path.join(tmp, "ran")

    assert {:error, message} = Config.load(write(tmp, ~s|File.write!("#{marker}", "")|))
    assert message =~ "only literal values"
    refute File.exists?(marker)

    assert {:error, _} = Config.load(write(tmp, ~s|%{plugins: [{:a, System.get_env("V")}]}|))
    assert {:error, "syntax error" <> _} = Config.load(write(tmp, "%{plugins: ["))
    assert Config.load(write(tmp, "")) == {:ok, %{safety: true, plugins: []}}

    assert {:error, "invalid plugin entry" <> _} =
             Config.load(write(tmp, ~s|%{plugins: [{:a, [:junk]}]}|))
  end

  test "put adds or replaces an entry and delete removes it, keeping the rest", %{tmp_dir: tmp} do
    path = Path.join(tmp, "new/plugins.exs")
    assert :ok = Config.put(path, {:a, "~> 1.0"})
    assert :ok = Config.put(path, {:b, github: "acme/b", tag: "v1", disable_hooks: ["x"]})

    assert {:ok, %{safety: true, plugins: [%{id: "a"}, %{id: "b", disable_hooks: ["x"]}]}} =
             Config.load(path)

    File.write!(path, String.replace(File.read!(path), "%{", "%{safety: false, "))
    assert :ok = Config.put(path, {:a, "~> 2.0"})

    assert {:ok, %{safety: false, plugins: [%{dep: {:a, "~> 2.0"}}, %{id: "b"}]}} =
             Config.load(path)

    # Written as Mix dependency tuples, the way a user would type them.
    assert File.read!(path) =~ ~s|{:a, "~> 2.0"}|
    assert File.read!(path) =~ ~s|{:b, [github: "acme/b", tag: "v1", disable_hooks: ["x"]]}|

    assert Config.delete(path, "nope") == {:error, :not_declared}
    assert :ok = Config.delete(path, "a")
    assert {:ok, %{safety: false, plugins: [%{id: "b"}]}} = Config.load(path)
  end

  test "put refuses a bad entry and leaves a broken file alone", %{tmp_dir: tmp} do
    assert {:error, "credentials in source URL" <> _} =
             Config.put(Path.join(tmp, "p.exs"), {:a, git: "https://u:p@host/r.git"})

    refute File.exists?(Path.join(tmp, "p.exs"))

    broken = write(tmp, "%{plugins: [")
    assert {:error, "syntax error" <> _} = Config.put(broken, {:a, "~> 1.0"})
    assert File.read!(broken) == "%{plugins: ["
  end

  test "mcp is a reserved plugin id", %{tmp_dir: tmp} do
    assert Config.load(write(tmp, ~s|%{plugins: [{:mcp, "~> 1.0"}]}|)) ==
             {:error, "mcp is a reserved plugin id"}
  end
end
