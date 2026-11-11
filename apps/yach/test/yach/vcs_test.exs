defmodule Yach.VCSTest do
  use ExUnit.Case, async: true

  alias Yach.VCS

  @moduletag :tmp_dir

  @skip_git if System.find_executable("git"), do: false, else: "git not installed"

  # Outside the test tree on purpose: the walk up would otherwise reach this
  # repository's own .jj directory.
  test "a directory outside any repository has no badge" do
    dir = Path.join(System.tmp_dir!(), "yach-vcs-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    assert %VCS{kind: :none} = VCS.read(dir)
    assert VCS.badge(VCS.read(dir)) == nil
  end

  test "detection walks up from a nested directory", %{tmp_dir: dir} do
    stub_jj(dir)
    nested = Path.join([dir, "a", "b"])
    File.mkdir_p!(nested)

    assert %VCS{kind: :jj, root: ^dir} = VCS.read(nested, run: jj_runner())
  end

  @tag skip: @skip_git
  test "a jj workspace wins over the colocated git repository", %{tmp_dir: dir} do
    stub_git(dir)
    stub_jj(dir)

    assert %VCS{kind: :jj} = VCS.read(dir, run: jj_runner())
  end

  @tag skip: @skip_git
  test "a clean git repository reports its branch", %{tmp_dir: dir} do
    init_repo(dir)

    assert %VCS{kind: :git, root: ^dir, label: "main", changed: 0, ahead: 0, behind: 0} =
             VCS.read(dir)
  end

  @tag skip: @skip_git
  test "git counts staged, modified and untracked files", %{tmp_dir: dir} do
    init_repo(dir)
    File.write!(Path.join(dir, "a.txt"), "changed\n")
    File.write!(Path.join(dir, "b.txt"), "new\n")
    git!(dir, ["add", "b.txt"])

    assert %VCS{changed: 2} = VCS.read(dir)
  end

  @tag skip: @skip_git
  test "git ahead and behind are read from the upstream", %{tmp_dir: dir} do
    upstream = Path.join(dir, "upstream")
    File.mkdir_p!(upstream)
    init_repo(upstream)
    repo = Path.join(dir, "repo")
    git!(dir, ["clone", upstream, repo])
    git!(repo, ["config", "user.email", "t@example.com"])
    git!(repo, ["config", "user.name", "T"])

    File.write!(Path.join(repo, "a.txt"), "ahead\n")
    git!(repo, ["commit", "-am", "ahead"])

    assert %VCS{ahead: 1, behind: 0} = VCS.read(repo)
  end

  @tag skip: @skip_git
  test "a detached HEAD is labelled by its commit", %{tmp_dir: dir} do
    init_repo(dir)
    sha = String.trim(git!(dir, ["rev-parse", "--short", "HEAD"]))
    git!(dir, ["checkout", "--detach"])

    assert %VCS{label: "HEAD@" <> label} = VCS.read(dir)
    assert label == sha
  end

  test "jj reports the first bookmark", %{tmp_dir: dir} do
    stub_jj(dir)

    assert %VCS{kind: :jj, label: "feat-x", changed: 2} =
             VCS.read(dir, run: jj_runner())
  end

  test "jj falls back to the change id when no bookmark is set", %{tmp_dir: dir} do
    stub_jj(dir)

    assert %VCS{label: "zkmvqprs"} = VCS.read(dir, run: jj_runner(bookmarks: ""))
  end

  @tag skip: @skip_git
  test "git lists the diff of modified, deleted and untracked files", %{tmp_dir: dir} do
    init_repo(dir)
    File.write!(Path.join(dir, "gone.txt"), "x\n")
    git!(dir, ["add", "gone.txt"])
    git!(dir, ["commit", "-m", "more"])

    File.write!(Path.join(dir, "a.txt"), "a\nb\n")
    File.rm!(Path.join(dir, "gone.txt"))
    File.mkdir_p!(Path.join(dir, "new"))
    File.write!(Path.join([dir, "new", "c.txt"]), "one\ntwo\n")

    assert %VCS{changed: 3, files: files} = VCS.read(dir)

    assert [
             %{path: "a.txt", added: 1, removed: 0, lines: ["@@ -1 +1,2 @@", " a", "+b"]},
             %{path: "gone.txt", added: 0, removed: 1, lines: ["@@ -1 +0,0 @@", "-x"]},
             %{
               path: "new/c.txt",
               added: 2,
               removed: 0,
               lines: ["@@ -0,0 +1,2 @@", "+one", "+two"]
             }
           ] = files
  end

  test "jj lists the diff of each changed file, renames under the new path", %{tmp_dir: dir} do
    stub_jj(dir)

    assert %VCS{files: [a, b]} = VCS.read(dir, run: jj_runner())
    assert %{path: "a.txt", added: 1, removed: 1, lines: ["@@ -1,1 +1,1 @@", "-old", "+new"]} = a
    assert %{path: "b.txt", added: 0, removed: 0, lines: []} = b
  end

  test "a huge diff keeps its counts and drops the lines past the cap", %{tmp_dir: dir} do
    stub_jj(dir)
    body = Enum.map_join(1..4000, "\n", &"+line #{&1}")

    diff = """
    diff --git a/big.txt b/big.txt
    --- a/big.txt
    +++ b/big.txt
    @@ -0,0 +1,4000 @@
    #{body}
    diff --git a/small.txt b/small.txt
    --- a/small.txt
    +++ b/small.txt
    @@ -1,1 +1,1 @@
    -a
    +b
    """

    assert %VCS{changed: 2, files: [big, small]} = VCS.read(dir, run: jj_runner(diff: diff))
    assert big.added == 4000
    assert length(big.lines) == 3000
    assert %{added: 1, removed: 1, lines: []} = small
  end

  test "a failing command yields no badge", %{tmp_dir: dir} do
    stub_git(dir)

    assert %VCS{kind: :none} = VCS.read(dir, run: fn _cmd, _args, _cwd -> {:error, :enoent} end)
    assert VCS.badge(VCS.read(dir, run: fn _cmd, _args, _cwd -> {:error, :enoent} end)) == nil
  end

  test "the badge names the vcs, the label and the dirty count" do
    clean = %VCS{kind: :git, label: "main", changed: 0}
    dirty = %VCS{kind: :git, label: "main", changed: 3}
    jj = %VCS{kind: :jj, label: "feat-x", changed: 1}

    assert VCS.badge(clean) == {"git main", :green}
    assert VCS.badge(dirty) == {"git main ±3", :yellow}
    assert VCS.badge(jj) == {"jj feat-x ±1", :yellow}
    assert VCS.badge(%VCS{kind: :none}) == nil
  end

  test "a long label is truncated but the dirty count survives" do
    long = %VCS{kind: :git, label: String.duplicate("b", 80), changed: 12}
    {text, :yellow} = VCS.badge(long)

    assert String.length(text) <= 40
    assert text =~ "…"
    assert String.starts_with?(text, "git b")
    assert String.ends_with?(text, " ±12")
  end

  @jj_diff """
  diff --git a/a.txt b/a.txt
  index de98044..a7bc997 100644
  --- a/a.txt
  +++ b/a.txt
  @@ -1,1 +1,1 @@
  -old
  +new
  diff --git a/old.txt b/b.txt
  rename from old.txt
  rename to b.txt
  """

  defp stub_git(dir), do: File.mkdir_p!(Path.join(dir, ".git"))
  defp stub_jj(dir), do: File.mkdir_p!(Path.join(dir, ".jj"))

  defp jj_runner(opts \\ []) do
    bookmarks = Keyword.get(opts, :bookmarks, "feat-x")

    fn
      "jj", ["log", "-r", "@", "--no-graph" | _], _cwd -> {:ok, bookmarks <> "\tzkmvqprs\n"}
      "jj", ["diff", "--git"], _cwd -> {:ok, Keyword.get(opts, :diff, @jj_diff)}
      cmd, args, _cwd -> flunk("unexpected #{cmd} #{inspect(args)}")
    end
  end

  defp init_repo(dir) do
    git!(dir, ["init"])
    git!(dir, ["config", "user.email", "t@example.com"])
    git!(dir, ["config", "user.name", "T"])
    git!(dir, ["checkout", "-b", "main"])
    File.write!(Path.join(dir, "a.txt"), "a\n")
    git!(dir, ["add", "a.txt"])
    git!(dir, ["commit", "-m", "init"])
  end

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    output
  end
end
