defmodule Yach.VCS do
  @moduledoc """
  Reads the working-copy state of a Git or Jujutsu repository.

  `read/1` walks up from the session directory to the first one holding `.jj`
  or `.git` and asks that tool for a snapshot. A jj workspace wins over the
  git repository next to it, because a colocated checkout is driven through
  jj. Anything that fails (no repository, tool missing, non-zero exit, no
  answer within `@timeout`) is `kind: :none`, so callers show no badge rather
  than an error.

  `badge/1` turns the snapshot into the text and color of a status-line
  segment, capped at 40 characters: the dirty count is kept and the label is
  shortened instead.

  The `:run` option (default `shell/3`) is the only I/O seam: tests pass a
  function returning canned command output.
  """

  @timeout 2_000
  @cap 40
  @jj_template ~S{bookmarks ++ "\t" ++ change_id.short()}

  defstruct kind: :none, root: nil, label: nil, changed: 0, ahead: 0, behind: 0

  @type kind :: :git | :jj | :none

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
          behind: non_neg_integer()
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
    case run.("git", ["status", "--porcelain=v2", "--branch"], root) do
      {:ok, output} -> parse_git(output, root)
      {:error, _reason} -> %__MODULE__{}
    end
  end

  defp parse_git(output, root) do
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
      behind: behind
    }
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
         {:ok, diff} <- run.("jj", ["diff", "--summary"], root) do
      %__MODULE__{
        kind: :jj,
        root: root,
        label: jj_label(log),
        changed: jj_changed(diff)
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

  defp jj_changed(diff), do: diff |> String.split("\n", trim: true) |> length()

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
