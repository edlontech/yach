defmodule Yach.VCS do
  @moduledoc """
  Reads the working-copy state of a Git or Jujutsu repository.

  `read/1` walks up from the session directory to the first one holding `.jj`
  or `.git` and asks that tool for a snapshot. A jj workspace wins over the
  git repository next to it, because a colocated checkout is driven through
  jj. Anything that fails (no repository, tool missing, non-zero exit, no
  answer within `@timeout`) is `kind: :none`, so callers show no badge rather
  than an error.

  The snapshot also carries the working-copy diff against the last commit as
  `files`, one entry per changed file. A file's `lines` are its unified-diff
  body from the first hunk header on; at most `@max_lines` are kept across all
  files, in order, while `added` and `removed` always count the whole change.
  Binary files, pure renames and files past the cap have no lines. Git's
  untracked files are read from disk as all-added, unless they are larger
  than `@max_untracked_bytes` or not UTF-8.

  `badge/1` turns the snapshot into the text and color of a status-line
  segment, capped at 40 characters: the dirty count is kept and the label is
  shortened instead.

  The `:run` option (default `shell/3`) is the only I/O seam: tests pass a
  function returning canned command output.
  """

  @timeout 2_000
  @cap 40
  @jj_template ~S{bookmarks ++ "\t" ++ change_id.short()}
  @max_lines 3_000
  @max_untracked_bytes 256_000
  # Fixed prefixes and unquoted paths, whatever the user's git config says.
  @git_diff ~w(-c core.quotePath=false diff HEAD --no-color --no-ext-diff) ++
              ~w(--src-prefix=a/ --dst-prefix=b/)

  defstruct kind: :none, root: nil, label: nil, changed: 0, ahead: 0, behind: 0, files: []

  @type kind :: :git | :jj | :none

  @typedoc "One changed file: `lines` are hunk headers and ` `, `+`, `-` lines."
  @type file :: %{
          path: String.t(),
          added: non_neg_integer(),
          removed: non_neg_integer(),
          lines: [String.t()]
        }

  @typedoc """
  `label` is the git branch, the first jj bookmark, `HEAD@<sha>` when git is
  detached, or the jj change id when no bookmark is set. `changed` counts the
  files git or jj reports as differing from the last commit.
  """
  @type t :: %__MODULE__{
          kind: kind(),
          root: Path.t() | nil,
          label: String.t() | nil,
          changed: non_neg_integer(),
          ahead: non_neg_integer(),
          behind: non_neg_integer(),
          files: [file()]
        }

  @typedoc "Runs a command in a directory; `{:ok, output}` only on exit 0."
  @type run :: (String.t(), [String.t()], Path.t() -> {:ok, String.t()} | {:error, term()})

  @doc """
  Snapshots the repository holding `cwd`. Options: `run:` a `t:run/0`.
  """
  @spec read(Path.t(), keyword()) :: t()
  def read(cwd, opts \\ []) do
    run = Keyword.get(opts, :run, &shell/3)

    case detect(cwd) do
      {:git, root} -> read_git(root, run)
      {:jj, root} -> read_jj(root, run)
      :none -> %__MODULE__{}
    end
  end

  @doc "The status-line text and color for `vcs`, or `nil` when there is nothing to show."
  @spec badge(t()) :: {String.t(), atom()} | nil
  def badge(%__MODULE__{kind: :none}), do: nil
  def badge(%__MODULE__{label: nil}), do: nil

  def badge(%__MODULE__{kind: kind, label: label, changed: changed}) do
    head = "#{kind} "
    suffix = if changed > 0, do: " ±#{changed}", else: ""
    budget = @cap - String.length(head) - String.length(suffix)
    color = if changed > 0, do: :yellow, else: :green

    {head <> fit_label(label, budget) <> suffix, color}
  end

  defp fit_label(label, budget) do
    if String.length(label) <= budget,
      do: label,
      else: String.slice(label, 0, max(budget - 1, 1)) <> "\u2026"
  end

  defp detect(cwd) do
    cwd |> Path.expand() |> find_root()
  end

  defp find_root(dir) do
    parent = Path.dirname(dir)

    cond do
      File.exists?(Path.join(dir, ".jj")) -> {:jj, dir}
      File.exists?(Path.join(dir, ".git")) -> {:git, dir}
      parent == dir -> :none
      true -> find_root(parent)
    end
  end

  defp read_git(root, run) do
    args = ~w(-c core.quotePath=false status --porcelain=v2 --branch --untracked-files=all)

    case run.("git", args, root) do
      {:ok, output} -> parse_git(output, root, run)
      {:error, _reason} -> %__MODULE__{}
    end
  end

  defp parse_git(output, root, run) do
    lines = String.split(output, "\n", trim: true)

    headers =
      for "# " <> header <- lines, into: %{} do
        case String.split(header, " ", parts: 2) do
          [key, value] -> {key, value}
          [key] -> {key, ""}
        end
      end

    {ahead, behind} = parse_ab(headers["branch.ab"])

    %__MODULE__{
      kind: :git,
      root: root,
      label: head_label(headers["branch.head"], headers["branch.oid"]),
      changed: Enum.count(lines, &(not String.starts_with?(&1, "#"))),
      ahead: ahead,
      behind: behind,
      files: git_files(root, run, for("? " <> path <- lines, do: path))
    }
  end

  # A repository with no commit yet has no HEAD to diff against, so only its
  # untracked files are listed.
  defp git_files(root, run, untracked) do
    tracked =
      case run.("git", @git_diff, root) do
        {:ok, diff} -> parse_diff(diff)
        {:error, _reason} -> []
      end

    {tracked, left} = cap(tracked, @max_lines)
    {untracked, _left} = Enum.map_reduce(untracked, left, &untracked(root, &1, &2))
    tracked ++ untracked
  end

  defp untracked(root, path, left) do
    full = Path.join(root, path)

    with true <- left > 0,
         {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_untracked_bytes <-
           File.stat(full),
         {:ok, content} when content != "" <- File.read(full),
         true <- String.valid?(content) do
      added = content |> String.trim_trailing("\n") |> String.split("\n")
      lines = ["@@ -0,0 +1,#{length(added)} @@" | Enum.map(added, &("+" <> &1))]
      [file] = elem(cap([%{path: path, added: length(added), removed: 0, lines: lines}], left), 0)
      {file, left - length(file.lines)}
    else
      _unreadable -> {%{path: path, added: 0, removed: 0, lines: []}, left}
    end
  end

  # Splits `git diff` (or `jj diff --git`) output into one entry per file.
  defp parse_diff(output) do
    output
    |> String.replace_invalid()
    |> String.split(~r/^diff --git /m, trim: true)
    |> Enum.map(fn chunk ->
      [header | rest] = chunk |> String.trim_trailing("\n") |> String.split("\n")
      {meta, body} = Enum.split_while(rest, &(not String.starts_with?(&1, "@@")))

      %{
        path: diff_path(header, meta),
        added: Enum.count(body, &String.starts_with?(&1, "+")),
        removed: Enum.count(body, &String.starts_with?(&1, "-")),
        lines: body
      }
    end)
  end

  # The new path, or the old one of a deleted file. Git ends a name holding
  # spaces with a tab; binary files and pure renames only have the header.
  defp diff_path(header, meta) do
    Enum.find_value(meta, fn
      "+++ b/" <> path -> String.trim_trailing(path, "\t")
      _line -> nil
    end) ||
      Enum.find_value(meta, fn
        "--- a/" <> path -> String.trim_trailing(path, "\t")
        _line -> nil
      end) || header |> String.split(" b/") |> List.last()
  end

  # Keeps at most `left` lines across `files`, in order.
  defp cap(files, left) do
    Enum.map_reduce(files, left, fn file, left ->
      lines = Enum.take(file.lines, left)
      {%{file | lines: lines}, left - length(lines)}
    end)
  end

  defp head_label("(detached)", oid), do: "HEAD@" <> String.slice(oid || "unknown", 0, 7)
  defp head_label("(initial)", _oid), do: "no commits"
  defp head_label(nil, _oid), do: nil
  defp head_label("", _oid), do: nil
  defp head_label(head, _oid), do: head

  defp parse_ab(nil), do: {0, 0}

  defp parse_ab(value) do
    value
    |> String.split(" ", trim: true)
    |> Enum.reduce({0, 0}, fn
      "+" <> count, {_ahead, behind} -> {String.to_integer(count), behind}
      "-" <> count, {ahead, _behind} -> {ahead, String.to_integer(count)}
      _other, acc -> acc
    end)
  rescue
    _error -> {0, 0}
  end

  defp read_jj(root, run) do
    with {:ok, log} <- run.("jj", ["log", "-r", "@", "--no-graph", "-T", @jj_template], root),
         {:ok, diff} <- run.("jj", ["diff", "--git"], root) do
      {files, _left} = diff |> parse_diff() |> cap(@max_lines)

      %__MODULE__{
        kind: :jj,
        root: root,
        label: jj_label(log),
        changed: length(files),
        files: files
      }
    else
      {:error, _reason} -> %__MODULE__{}
    end
  end

  defp jj_label(log) do
    case String.split(String.trim(log), "\t", parts: 2) do
      [bookmarks, change_id] ->
        case String.split(String.trim(bookmarks), " ", trim: true) do
          [first | _rest] -> first
          [] -> String.trim(change_id)
        end

      [change_id] ->
        String.trim(change_id)
    end
  end

  defp shell(command, args, dir) do
    case System.find_executable(command) do
      nil ->
        {:error, :enoent}

      path ->
        task =
          Task.async(fn ->
            System.cmd(path, args,
              cd: dir,
              stderr_to_stdout: true,
              env: [{"GIT_OPTIONAL_LOCKS", "0"}, {"GIT_TERMINAL_PROMPT", "0"}]
            )
          end)

        case Task.yield(task, @timeout) || Task.shutdown(task, :brutal_kill) do
          {:ok, {output, 0}} -> {:ok, output}
          {:ok, {output, _status}} -> {:error, output}
          _timeout -> {:error, :timeout}
        end
    end
  end
end
