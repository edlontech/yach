defmodule Yach.Path do
  @moduledoc """
  Resolves a path through symlinks so a safety check sees the real target.

  Erlang and Elixir have no realpath. `resolve/2` walks the path component by
  component with `File.lstat/1`, follows each symlink it meets (relative links
  are resolved against the directory holding them) and keeps walking past
  missing components so new files resolve to the directory they would be
  created in. `.` and `..` are applied to the directory resolved so far, as
  the kernel does, never collapsed by text up front.
  """

  @max_links 40

  @doc "Resolves `path` relative to `cwd` through symlinks, allowing missing components; returns `{:ok, path}` or a filesystem or symlink-loop error."
  @spec resolve(Path.t(), Path.t()) :: {:ok, Path.t()} | {:error, :loop | File.posix()}
  def resolve(path, cwd) do
    [root | components] = path |> Path.absname(cwd) |> Path.split()
    walk(root, components, 0)
  end

  @doc "Runs a file update on the resolved path, one writer at a time across sessions."
  @spec with_write_lock(Path.t(), Path.t(), (Path.t() -> result)) :: result | {:error, String.t()}
        when result: term()
  def with_write_lock(path, cwd, fun) do
    case resolve(path, cwd) do
      {:ok, target} ->
        Registry.lock(Yach.Session.Registry, {:write, target}, fn -> fun.(target) end)

      {:error, reason} ->
        {:error, "#{reason}: #{path}"}
    end
  end

  @doc "True when `path` is `root` or below it, comparing path components."
  @spec within?(Path.t(), Path.t()) :: boolean()
  def within?(path, root), do: List.starts_with?(Path.split(path), Path.split(root))

  defp walk(_current, _rest, links) when links > @max_links, do: {:error, :loop}
  defp walk(current, [], _links), do: {:ok, current}
  defp walk(current, ["." | rest], links), do: walk(current, rest, links)
  defp walk(current, [".." | rest], links), do: walk(Path.dirname(current), rest, links)

  defp walk(current, [component | rest], links) do
    candidate = Path.join(current, component)

    case File.lstat(candidate) do
      {:ok, %File.Stat{type: :symlink}} -> follow(candidate, current, rest, links)
      {:ok, _stat} -> walk(candidate, rest, links)
      {:error, :enoent} -> walk(candidate, rest, links)
      {:error, reason} -> {:error, reason}
    end
  end

  defp follow(link, current, rest, links) do
    with {:ok, target} <- File.read_link(link) do
      [root | components] = target |> Path.absname(current) |> Path.split()
      walk(root, components ++ rest, links + 1)
    end
  end
end
