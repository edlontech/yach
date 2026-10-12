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

    assert {:ok, %{safety: true, plugins: [a, b]}} = Config.load(path, [])
    assert a == %{id: "a", dep: {:a, "~> 1.0"}, disable_hooks: []}
    assert b == %{id: "b", dep: {:b, path: Path.expand("../b", tmp)}, disable_hooks: ["x"]}
  end

  test "safety can be turned off and a missing file is the empty config", %{tmp_dir: tmp} do
    assert Config.load(write(tmp, "%{plugins: [], safety: false}"), []) ==
             {:ok, %{safety: false, plugins: []}}

    assert Config.load(Path.join(tmp, "nope.exs"), []) == {:ok, %{safety: true, plugins: []}}
  end

  test "rejects duplicates, credential urls, unknown keys and the wrong shape", %{tmp_dir: tmp} do
    assert {:error, "duplicate plugin id a" <> _} =
             Config.load(write(tmp, ~s|%{plugins: [{:a, "~> 1.0"}, {:a, "~> 2.0"}]}|), [])

    assert {:error, "credentials in source URL for a" <> _} =
             Config.load(write(tmp, ~s|%{plugins: [{:a, git: "https://u:p@host/r.git"}]}|), [])

    assert {:error, "credentials in source URL for a" <> _} =
             Config.load(write(tmp, ~s|%{plugins: [{:a, git: "https://ghp_x@host/r.git"}]}|), [])

    assert {:ok, %{plugins: [_]}} =
             Config.load(write(tmp, ~s|%{plugins: [{:a, git: "ssh://git@host/r.git"}]}|), [])

    assert {:error, "unknown config keys" <> _} =
             Config.load(write(tmp, "%{plugins: [], x: 1}"), [])

    assert {:error, _} = Config.load(write(tmp, ~s|[{:a, "~> 1.0"}]|), [])
    assert {:error, _} = Config.load(write(tmp, ~s|%{plugins: [{"a", "~> 1.0"}]}|), [])
  end

  test "a hanging or raising config is an error, not a hang", %{tmp_dir: tmp} do
    assert {:error, "timed out" <> _} =
             Config.load(write(tmp, "Process.sleep(:infinity)"), timeout: 50)

    assert {:error, _} = Config.load(write(tmp, ~s|raise "boom"|), [])
    assert {:error, _} = Config.load(write(tmp, "exit(:boom)"), [])
    assert {:error, _} = Config.load(write(tmp, "throw(:x)"), [])

    assert {:error, "invalid plugin entry" <> _} =
             Config.load(write(tmp, ~s|%{plugins: [{:a, [:junk]}]}|), [])
  end

  test "mcp is a reserved plugin id", %{tmp_dir: tmp} do
    assert Config.load(write(tmp, ~s|%{plugins: [{:mcp, "~> 1.0"}]}|), []) ==
             {:error, "mcp is a reserved plugin id"}
  end
end
