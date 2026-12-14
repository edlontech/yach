defmodule Yach.Tools.SearchTest do
  use ExUnit.Case, async: true

  alias Yach.Permissions.Policies
  alias Yach.Permissions.Request
  alias Yach.Tools.Search

  @moduletag :tmp_dir

  test "Cedar sees the resolved search root, including the default", %{tmp_dir: home} do
    cwd = Path.join(home, "project")
    File.mkdir!(cwd)
    File.mkdir!(Path.join(home, ".yach"))
    File.ln_s!(".", Path.join(cwd, "alias"))

    File.write!(Path.join(home, ".yach/permissions.cedar"), """
    forbid (principal, action, resource == Yach::Tool::"search")
    when { context has path && context.path == context.project };
    """)

    {:ok, server} = start_supervised({Policies, name: nil, home: home})
    assert {:ok, _} = Yach.Tool.Registry.lookup("search")

    for args <- [%{"pattern" => "hit"}, %{"pattern" => "hit", "path" => "alias"}] do
      request = Request.build("search", args, %{cwd: cwd, session_id: "s"})
      assert request.context["inside_project"]
      assert {:deny, _, []} = Policies.evaluate(server, cwd, request)
    end
  end

  test "rejects malformed arguments before launching rg", %{tmp_dir: cwd} do
    for invalid <- [
          %{"pattern" => 1},
          %{"path" => ""},
          %{"include" => ["*"]},
          %{"limit" => 0},
          %{"context" => 11},
          %{"pattern" => "a\0b"}
        ] do
      args = Map.merge(%{"pattern" => "hit"}, invalid)
      assert {:error, _} = Search.call(args, %{cwd: cwd})
    end
  end

  test "keeps searches inside the resolved project", %{tmp_dir: cwd} do
    root = Path.join(cwd, "project")
    File.mkdir!(root)
    File.write!(Path.join(cwd, "private"), "hit")
    File.ln_s!("../private", Path.join(root, "link"))

    for path <- ["../private", "link"] do
      assert {:error, reason} = Search.call(%{"path" => path, "pattern" => "hit"}, %{cwd: root})
      assert reason =~ "project"
    end
  end

  @tag skip: is_nil(System.find_executable("rg"))
  test "does not silently ignore the include glob on a single file", %{tmp_dir: cwd} do
    File.write!(Path.join(cwd, "one.txt"), "hit")
    args = %{"path" => "one.txt", "pattern" => "hit", "include" => "*.ex"}
    assert {:error, reason} = Search.call(args, %{cwd: cwd})
    assert reason =~ "include"
  end

  @tag skip: is_nil(System.find_executable("rg"))
  test "caps matching lines globally and flags incomplete output", %{tmp_dir: cwd} do
    for name <- ~w(a b c), do: File.write!(Path.join(cwd, name), "hit\n")
    assert {:ok, result} = Search.call(%{"pattern" => "hit", "limit" => 2}, %{cwd: cwd})
    assert length(Regex.scan(~r/1:hit/, result)) == 2
    assert result =~ "truncated"

    File.write!(Path.join(cwd, "big"), String.duplicate("x", 60_000))
    assert {:ok, result} = Search.call(%{"pattern" => "^x", "path" => "big"}, %{cwd: cwd})
    assert result =~ "truncated"
    assert byte_size(result) <= 50_000
  end

  @tag skip: is_nil(System.find_executable("rg"))
  test "treats switches as data and distinguishes no matches from errors", %{tmp_dir: cwd} do
    File.write!(Path.join(cwd, "-"), "--help\n")
    args = %{"path" => "-", "pattern" => "--help"}
    assert {:ok, result} = Search.call(args, %{cwd: cwd})
    assert result =~ "1:--help"
    assert {:ok, "No matches"} = Search.call(%{args | "pattern" => "miss"}, %{cwd: cwd})
    assert {:error, _} = Search.call(%{args | "pattern" => "["}, %{cwd: cwd})
  end

  @tag skip: is_nil(System.find_executable("rg"))
  test "groups matching lines by file with numbered context and respects ignores", %{tmp_dir: cwd} do
    File.write!(Path.join(cwd, "one.ex"), "first\nhit 1\nhit 2\nlast\n")
    File.write!(Path.join(cwd, "two.ex"), "hit 3\n")
    File.write!(Path.join(cwd, "skip.txt"), "hit 4\n")
    File.write!(Path.join(cwd, "ignored.ex"), "hit 5\n")
    File.write!(Path.join(cwd, ".gitignore"), "ignored.ex\n")

    args = %{"pattern" => "hit [0-9]", "include" => "*.ex", "context" => 1}
    assert {:ok, result} = Search.call(args, %{cwd: cwd})
    assert result =~ "one.ex\n1-first\n2:hit 1\n3:hit 2\n4-last"
    assert result =~ "two.ex\n1:hit 3"
    assert result =~ "3 matching lines in 2 files"
    refute result =~ "hit 4"
    refute result =~ "hit 5"
  end
end
