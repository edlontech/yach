defmodule Yach.Tools.Search do
  @moduledoc "Searches project text with ripgrep, grouping matching lines and context by file."
  @behaviour Yach.Tool
  alias Yach.Tool.Output

  @impl true
  def spec do
    %Sycophant.Tool{
      name: "search",
      description:
        "Search project text with ripgrep instead of bash. Returns paths, matching line numbers (:) and context (-). Respects ignore files.",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "pattern" => %{"type" => "string", "description" => "ripgrep regular expression"},
          "path" => %{
            "type" => "string",
            "description" => "File or directory, default project root"
          },
          "include" => %{
            "type" => "string",
            "description" => "Filename glob for directory searches, e.g. *.ex"
          },
          "context" => %{"type" => "integer", "minimum" => 0, "maximum" => 10},
          "limit" => %{
            "type" => "integer",
            "minimum" => 1,
            "description" => "Matching lines across files, default 100"
          }
        },
        "required" => ["pattern"]
      },
      function: nil,
      strict: false
    }
  end

  @impl true
  def call(%{"pattern" => pattern} = args, %{cwd: cwd}) do
    path = Map.get(args, "path", ".")
    context = Map.get(args, "context", 0)
    limit = Map.get(args, "limit", 100)
    glob = args["include"]

    with :ok <- validate(pattern, path, glob, context, limit),
         {:ok, root} <- Yach.ProjectTrust.canonical_root(cwd),
         {:ok, target} <- Yach.Path.resolve(path, cwd),
         :ok <- check_path(target, root, glob),
         rg when is_binary(rg) <- System.find_executable("rg") do
      flags = ~w(--no-config --json --no-require-git --no-follow -j1)
      relative = "./" <> Path.relative_to(target, root)
      argv = flags ++ filter(glob) ++ ["-C", to_string(context), "-e", pattern, "--", relative]
      run(rg, argv, root, limit)
    else
      nil -> {:error, "search requires ripgrep (rg) on PATH"}
      {:error, reason} -> {:error, "search: #{reason}"}
    end
  end

  def call(_, _), do: {:error, "missing pattern"}

  defp validate(pattern, path, glob, context, limit) do
    cond do
      not valid_string?(pattern) -> {:error, "expected a nonempty pattern"}
      not valid_string?(path) -> {:error, "expected a nonempty path"}
      not is_nil(glob) and not valid_string?(glob) -> {:error, "expected a filename glob"}
      context not in 0..10 -> {:error, "context must be an integer from 0 to 10"}
      not is_integer(limit) or limit < 1 -> {:error, "limit must be a positive integer"}
      true -> :ok
    end
  end

  defp valid_string?(s), do: is_binary(s) and s != "" and not String.contains?(s, <<0>>)

  defp check_path(target, root, glob) do
    cond do
      not Yach.Path.within?(target, root) -> {:error, "path is outside the project"}
      File.dir?(target) -> :ok
      not is_nil(glob) -> {:error, "include requires a directory"}
      File.regular?(target) -> :ok
      true -> {:error, "expected an existing file or directory"}
    end
  end

  # Unlike --glob, a file type narrows results without overriding ignore files.
  defp filter(nil), do: []
  defp filter(glob), do: ["--type-add=yach:#{glob}", "--type=yach"]

  defp run(rg, argv, cwd, limit) do
    {lines, bytes} = Output.limits()

    port =
      Port.open({:spawn_executable, rg}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:line, 1_000_000},
        cd: cwd,
        args: argv
      ])

    try do
      collect(port, %{
        output: [],
        matches: 0,
        files: 0,
        path: nil,
        limit: limit,
        lines: lines - 1,
        bytes: bytes
      })
    after
      close(port)
    end
  rescue
    e in [ArgumentError, ErlangError] -> {:error, "ripgrep: #{Exception.message(e)}"}
  end

  defp close(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp collect(port, acc) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        case JSON.decode(line) do
          {:ok, %{"type" => type, "data" => data}} when type in ["match", "context"] ->
            append(port, acc, type, data)

          {:ok, _} ->
            collect(port, acc)

          _ ->
            {:error, "ripgrep: " <> String.slice(line, 0, 500)}
        end

      {^port, {:data, {:noeol, _}}} ->
        finish(acc, true)

      {^port, {:exit_status, 0}} ->
        finish(acc, false)

      {^port, {:exit_status, 1}} ->
        {:ok, "No matches"}

      {^port, {:exit_status, status}} ->
        {:error, "ripgrep exited with status #{status}"}
    end
  end

  defp append(port, acc, type, %{
         "path" => %{"text" => path},
         "lines" => %{"text" => text},
         "line_number" => n
       }) do
    new_file = path != acc.path
    heading = if new_file, do: [String.trim_leading(path, "./"), "\n"], else: []
    separator = if type == "match", do: ":", else: "-"
    line = [heading, to_string(n), separator, String.trim_trailing(text, "\n"), "\n"]
    bytes = acc.bytes - IO.iodata_length(line)
    lines = acc.lines - if(new_file, do: 2, else: 1)

    if lines < 0 or bytes < 64 or beyond_limit?(acc, new_file, type) do
      finish(acc, true)
    else
      collect(port, %{
        acc
        | path: path,
          output: [line | acc.output],
          lines: lines,
          bytes: bytes,
          matches: acc.matches + if(type == "match", do: 1, else: 0),
          files: acc.files + if(new_file, do: 1, else: 0)
      })
    end
  end

  defp append(_port, _acc, _type, _data), do: {:error, "ripgrep returned non-UTF-8 text or paths"}

  # Keep trailing context for the final match, not the next file's leading context.
  defp beyond_limit?(acc, new_file, type),
    do: acc.matches == acc.limit and (new_file or type == "match")

  defp finish(acc, truncated) do
    lines = if acc.matches == 1, do: "line", else: "lines"
    files = if acc.files == 1, do: "file", else: "files"
    summary = "#{acc.matches} matching #{lines} in #{acc.files} #{files}"
    note = if truncated, do: " [truncated]", else: ""

    {:ok,
     IO.iodata_to_binary([Enum.reverse(acc.output), String.slice(summary <> note, 0, acc.bytes)])}
  end
end
