defmodule Yach.Memory do
  @moduledoc """
  Per-project memory: small facts (preferences, decisions, specific details)
  the agent keeps across sessions.

  Each memory is one Markdown file with YAML frontmatter holding `name`,
  `description` and `type`, stored under `~/.yach/memory/<basename>-<hash>/`.
  The folder lives outside the project, so memories stay private and a cloned
  repository cannot plant its own. The system prompt lists the index
  (`prompt/1`); bodies are read on demand through the `memory` tool. Nothing
  is cached: every call reads the disk, so hand edits apply on the next
  request. Files without a `name` and `description` are skipped.
  """

  @types ~w(preference decision detail)
  @name ~r/\A[a-z0-9][a-z0-9-]{0,63}\z/

  @type entry :: %{name: String.t(), description: String.t(), type: String.t(), path: Path.t()}

  @doc "The memory types a saved memory may have."
  @spec types() :: [String.t()]
  def types, do: @types

  @doc "Memory folder for a project root, named after its basename and a hash of the full path."
  @spec dir(Path.t()) :: Path.t()
  def dir(project) do
    home = Application.get_env(:yach, :plugins_home) || System.user_home!()
    hash = :crypto.hash(:sha256, project) |> Base.encode16(case: :lower) |> binary_part(0, 8)
    Path.join([home, ".yach", "memory", "#{Path.basename(project)}-#{hash}"])
  end

  @doc "The project's memories, sorted by type then name."
  @spec list(Path.t()) :: [entry()]
  def list(project) do
    for path <- project |> dir() |> Path.join("*.md") |> Path.wildcard(),
        {:ok, text} <- [File.read(path)],
        {:ok, %{"name" => name, "description" => description} = meta, _body} <-
          [Yach.Frontmatter.parse(text)],
        is_binary(name) and is_binary(description) do
      %{name: name, description: description, type: string(meta["type"]), path: path}
    end
    |> Enum.sort_by(&{&1.type, &1.name})
  end

  @doc "The full text of the memory named `name`."
  @spec read(Path.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def read(project, name) do
    with {:ok, entry} <- find(project, name) do
      case File.read(entry.path) do
        {:ok, text} -> {:ok, text}
        {:error, reason} -> {:error, "cannot read memory #{name}: #{:file.format_error(reason)}"}
      end
    end
  end

  @doc "Writes `<name>.md`, replacing any memory with that name."
  @spec save(Path.t(), String.t(), String.t(), String.t(), String.t()) ::
          {:ok, Path.t()} | {:error, String.t()}
  def save(project, name, description, type, body) do
    path = Path.join(dir(project), "#{name}.md")

    # JSON strings are valid YAML scalars, so any description round-trips.
    text =
      "---\nname: #{name}\ndescription: #{JSON.encode!(description)}\ntype: #{type}\n---\n\n" <>
        String.trim(body) <> "\n"

    cond do
      not Regex.match?(@name, name) ->
        {:error, "name must be a lowercase slug (a-z, 0-9, -), at most 64 characters"}

      type not in @types ->
        {:error, "type must be one of: #{Enum.join(@types, ", ")}"}

      String.trim(description) == "" ->
        {:error, "description must not be empty"}

      true ->
        with :ok <- File.mkdir_p(Path.dirname(path)),
             :ok <- File.write(path, text) do
          {:ok, path}
        else
          {:error, reason} -> {:error, "cannot save memory: #{:file.format_error(reason)}"}
        end
    end
  end

  @doc "Removes the memory named `name`."
  @spec delete(Path.t(), String.t()) :: :ok | {:error, String.t()}
  def delete(project, name) do
    with {:ok, entry} <- find(project, name) do
      case File.rm(entry.path) do
        :ok ->
          :ok

        {:error, reason} ->
          {:error, "cannot delete memory #{name}: #{:file.format_error(reason)}"}
      end
    end
  end

  @doc "The `# Memory` system prompt section listing `memories`, or `\"\"` when there are none."
  @spec prompt([entry()]) :: String.t()
  def prompt([]), do: ""

  def prompt(memories) do
    entries =
      Enum.map_join(memories, "\n", fn m ->
        ~s(  <memory name="#{escape(m.name)}" type="#{escape(m.type)}">#{escape(m.description)}</memory>)
      end)

    """
    # Memory

    Facts saved for this project in earlier sessions. Read a memory with the \
    `memory` tool (read) before work its description touches, and follow it. \
    Update one by saving its name again; delete it when it turns out wrong.

    <memories>
    #{entries}
    </memories>
    """
  end

  defp find(project, name) do
    case Enum.find(list(project), &(&1.name == name)) do
      nil -> {:error, "unknown memory: #{name}"}
      entry -> {:ok, entry}
    end
  end

  defp string(value) when is_binary(value), do: value
  defp string(_value), do: ""

  defp escape(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
  end
end
