defmodule YachTui.Completion do
  @moduledoc """
  The completion menu shown above the input: slash commands while the input is
  a single `/word`, project files while the text before the cursor ends in an
  `@query` mention.

  `items` are `{word, description}` pairs; file items have an empty
  description. The list may be empty, in which case nothing is shown and keys
  are not intercepted. A command menu filters by prefix and starts on an exact
  match; a file menu ranks paths fuzzily (`fuzzy/2`) and keeps the mention in
  `query` so the caller can replace it.
  """

  defstruct kind: :command, items: [], selected: 0, query: ""

  @type item :: {String.t(), String.t()}
  @type t :: %__MODULE__{
          kind: :command | :file,
          items: [item()],
          selected: non_neg_integer(),
          query: String.t()
        }

  @max_files 50
  @list_limit 20_000
  @list_timeout 2_000
  @boundary ~c"/_-. "

  @doc "Matches `input` against `commands`; `nil` unless `input` is a `/` followed by no whitespace."
  @spec match([item()], String.t()) :: t() | nil
  def match(commands, "/" <> _ = input) do
    if input =~ ~r/\s/u do
      nil
    else
      items = Enum.filter(commands, fn {word, _} -> String.starts_with?(word, input) end)
      selected = Enum.find_index(items, fn {word, _} -> word == input end) || 0
      %__MODULE__{items: items, selected: selected}
    end
  end

  def match(_commands, _input), do: nil

  @doc """
  Matches the text `before` the cursor against `paths`; `nil` unless it ends
  in `@query`, an `@` at the start or after whitespace followed by no
  whitespace.
  """
  @spec files([String.t()], String.t()) :: t() | nil
  def files(paths, before) do
    case Regex.run(~r/(?:^|\s)@(\S*)$/u, before) do
      [_, query] ->
        items = for path <- fuzzy(paths, query), do: {path, ""}
        %__MODULE__{kind: :file, items: items, query: query}

      nil ->
        nil
    end
  end

  @doc """
  The best #{@max_files} `paths` holding the characters of `query` in order,
  ignoring case. A run of consecutive characters, a character after `/`, `_`,
  `-`, `.` or a space, and the query as a substring of the file name rank
  higher; ties go to the shorter file name, then the shorter path.
  """
  @spec fuzzy([String.t()], String.t()) :: [String.t()]
  def fuzzy(paths, query) do
    query = query |> String.downcase() |> String.to_charlist()

    paths
    |> Enum.flat_map(fn path ->
      case score(path, query) do
        nil -> []
        score -> [{path, score}]
      end
    end)
    |> Enum.sort_by(fn {path, score} ->
      {-score, String.length(Path.basename(path)), String.length(path), path}
    end)
    |> Enum.take(@max_files)
    |> Enum.map(&elem(&1, 0))
  end

  defp score(path, query) do
    lower = String.downcase(path)

    with score when is_integer(score) <-
           subsequence(String.to_charlist(lower), query, ?/, false, 0) do
      needle = List.to_string(query)
      name = if String.contains?(Path.basename(lower), needle), do: 20, else: 0
      whole = if String.contains?(lower, needle), do: 10, else: 0
      score + name + whole
    end
  end

  defp subsequence(_chars, [], _prev, _matched?, score), do: score
  defp subsequence([], _query, _prev, _matched?, _score), do: nil

  defp subsequence([c | chars], [c | query], prev, matched?, score) do
    bonus = 1 + if(matched?, do: 4, else: 0) + if(prev in @boundary, do: 3, else: 0)
    subsequence(chars, query, c, true, score + bonus)
  end

  defp subsequence([c | chars], query, _prev, _matched?, score),
    do: subsequence(chars, query, c, false, score)

  @doc """
  Lists the files under `cwd` as relative paths, sorted, honouring ignore
  files: `rg --files` when ripgrep is installed, otherwise
  `git ls-files`. Returns `[]` when `cwd` is not a directory or neither tool
  works within #{@list_timeout} ms. At most #{@list_limit} paths are kept.
  """
  @spec list_files(Path.t() | nil) :: [String.t()]
  def list_files(cwd) do
    with true <- is_binary(cwd) and File.dir?(cwd),
         {:error, _} <- run("rg", ~w(--files --hidden --glob !.git --glob !.jj), cwd),
         {:error, _} <- run("git", ~w(ls-files --cached --others --exclude-standard), cwd) do
      []
    else
      false ->
        []

      {:ok, output} ->
        output |> String.split("\n", trim: true) |> Enum.take(@list_limit) |> Enum.sort()
    end
  end

  defp run(command, args, cwd) do
    with path when is_binary(path) <- System.find_executable(command),
         task = Task.async(fn -> System.cmd(path, args, cd: cwd) end),
         {:ok, {output, 0}} <-
           Task.yield(task, @list_timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, output}
    else
      _error -> {:error, command}
    end
  end

  @doc "Returns the completion menu with its selection moved up or down, without wrapping."
  @spec move(t(), :up | :down) :: t()
  def move(completion, :up), do: %{completion | selected: max(completion.selected - 1, 0)}

  def move(completion, :down),
    do: %{completion | selected: min(completion.selected + 1, length(completion.items) - 1)}

  @doc "The selected word: a command or a file path."
  @spec selected(t()) :: String.t()
  def selected(completion), do: completion.items |> Enum.at(completion.selected) |> elem(0)
end
