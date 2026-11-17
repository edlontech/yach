defmodule Yach.Permissions.Notes do
  @moduledoc """
  Per-project review notes: decisions the user made in auto-mode permission
  dialogs, kept under `~/.yach/review_notes/` and read by the reviewer as
  precedent. They live outside the project so a cloned repository cannot ship
  its own approvals.
  """

  @tail 100

  @doc "Directory holding every project's notes file."
  @spec dir() :: Path.t()
  def dir do
    home = Application.get_env(:yach, :plugins_home) || System.user_home!()
    Path.join([home, ".yach", "review_notes"])
  end

  @doc "Notes file for a project root, named after its basename and a hash of the full path."
  @spec path(Path.t()) :: Path.t()
  def path(project) do
    hash = :crypto.hash(:sha256, project) |> Base.encode16(case: :lower) |> binary_part(0, 8)
    Path.join(dir(), "#{Path.basename(project)}-#{hash}.md")
  end

  @doc "Appends one dated decision line, starting the file with a header naming the project."
  @spec append(Path.t(), String.t()) :: :ok | {:error, File.posix()}
  def append(project, entry) do
    path = path(project)
    header = if File.exists?(path), do: "", else: "# Review notes for #{project}\n\n"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         do: File.write(path, header <> "- #{Date.utc_today()} #{entry}\n", [:append])
  end

  @doc "The last #{@tail} lines of a project's notes, or nil when there are none."
  @spec recent(Path.t()) :: String.t() | nil
  def recent(project) do
    with {:ok, text} <- File.read(path(project)),
         [_ | _] = lines <- String.split(text, "\n", trim: true) do
      lines |> Enum.take(-@tail) |> Enum.join("\n")
    else
      _ -> nil
    end
  end
end
