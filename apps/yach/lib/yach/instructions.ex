defmodule Yach.Instructions do
  @moduledoc """
  Reads `AGENTS.md` instruction files for the system prompt:
  `~/.yach/AGENTS.md` for every session, then `<cwd>/AGENTS.md` once the
  project is trusted. Missing or blank files are skipped. Nothing is cached.
  """

  @doc """
  The `{path, text}` instruction files visible from `cwd`, global first.

  `home:` defaults to the user's home; `trusted?:` defaults to
  `Yach.ProjectTrust.trusted?/1`.
  """
  @spec list(Path.t(), keyword()) :: [{Path.t(), String.t()}]
  def list(cwd, opts \\ []) do
    cwd = Path.expand(cwd)
    home = opts |> Keyword.get(:home, System.user_home!()) |> Path.expand()
    trusted? = Keyword.get_lazy(opts, :trusted?, fn -> Yach.ProjectTrust.trusted?(cwd) end)
    project = if trusted?, do: [Path.join(cwd, "AGENTS.md")], else: []

    for path <- [Path.join(home, ".yach/AGENTS.md") | project],
        {:ok, text} <- [File.read(path)],
        text = String.trim(text),
        text != "",
        do: {path, text}
  end
end
