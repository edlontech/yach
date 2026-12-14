defmodule Yach.Prompt do
  @moduledoc """
  Builds the text sent to the model: the system prompt with its skills
  listing, agent catalog and AGENTS.md instructions, and user messages that carry armed skills. Pure functions, no IO.
  """

  alias Yach.Skill

  @skills_intro """
  # Skills

  Skills are folders of instructions for specific tasks. When a task matches a \
  skill's description, read its SKILL.md with the read tool before doing the \
  work and follow it. Relative paths inside a skill resolve against the skill's \
  folder.
  """

  @skills_tool_intro """
  # Skills

  Skills are folders of instructions for specific tasks. When a task matches a \
  skill's description, load it with the `skill` tool before doing the work and \
  follow it. Relative paths inside a skill resolve against the skill's folder.
  """

  @agents_intro """
  # Agents

  Agents are teammates you can spawn with the `agents` tool to work in \
  parallel. Spawn one when a task matches its description.
  """

  @codemode """
  # Codemode

  The `codemode` tool runs an Elixir script that calls the other tools with \
  `Tools.call/2` and `Tools.many/1`. Only what the script prints and its last value \
  reach you. Use it when the script works on tool output in your place:
  - a step needs another call's output (list files, then read only the matching ones)
  - you only need part of a large output (filter, count or extract with Enum, String, Regex)
  - the same call repeats over many items and you need a summary, not every result

  Do not use it to batch calls and print their output unchanged. When you want to read \
  the results in full, call the tools directly, in parallel: each result stays separate \
  and complete, while a script's whole output shares one limit. Also use direct calls \
  for `todo`, `skill`, a single simple action and edits you want to see one by one.

  Nested calls keep their own output limits. For exact counts, reduce at the source \
  (for example, `rg -c`) or follow every page of a read.

  With `jobs` available, return the last three nonempty output lines per failed shell job:

  ```elixir
  jobs = Tools.call("jobs", %{"action" => "list"})
  ids = for [_, id] <- Regex.scan(~r/^job (j[0-9]+) \\(bash\\) exit [1-9]/m, jobs), do: id
  ids
  |> Enum.map(&{"jobs", %{"action" => "output", "id" => &1}})
  |> Tools.many()
  |> Enum.map(fn
    {:ok, log} -> log |> String.split("\\n", trim: true) |> tl() |> Enum.take(-3)
    {:error, reason} -> reason
  end)
  |> then(&Enum.zip(ids, &1))
  ```
  """

  @instructions_intro """
  # Instructions

  Instructions from AGENTS.md files. Follow them; when they conflict, the \
  later (more specific) file wins.
  """

  @doc """
  The system prompt: `base` when given, otherwise a short default naming
  `cwd`, followed by guidance on when to use `codemode` when `tools` (the
  advertised tool names) include it, the `{path, text}` `instructions`
  (AGENTS.md files), an `<available_skills>` listing when `skills` is not
  empty, pointing at the `skill` tool when advertised and the read tool
  otherwise, an `<available_agents>` listing when `opts[:catalog]` is not
  empty, and `opts[:panels]`, the `# Panels` section `Yach.Panel.prompt/1`
  renders, when it is not empty, then `opts[:memories]`, the `# Memory` section
  `Yach.Memory.prompt/1` renders, when it is not empty.

  `opts[:identity]`, a `%{handle: _, parent: _}` map given to agent
  sessions, adds a paragraph right after `base` naming the agent and the
  parent its final messages are returned to. `opts[:agent_tools]` supplies
  the agent's tool allowlist for MCP guidance after shared instructions.
  Agents with the `skill` tool get skill paths on load rather than in the listing.
  """
  @spec system(
          String.t() | nil,
          Path.t(),
          [Skill.t()],
          [{Path.t(), String.t()}],
          [String.t()],
          catalog: [Yach.Agent.t()],
          agent_tools: [String.t()],
          identity: %{handle: String.t(), parent: String.t()} | nil,
          panels: String.t(),
          memories: String.t()
        ) :: String.t()
  def system(base, cwd, skills, instructions \\ [], tools \\ [], opts \\ []) do
    base = if is_binary(base) and base != "", do: base, else: default(cwd)

    base <>
      identity(opts[:identity]) <>
      codemode(tools) <>
      instructions(instructions) <>
      mcp_access(opts[:agent_tools], tools) <>
      skills(skills, tools, opts[:identity]) <>
      catalog(Keyword.get(opts, :catalog, [])) <>
      section(Keyword.get(opts, :panels, "")) <> section(Keyword.get(opts, :memories, ""))
  end

  @doc """
  The user message for `text`. Armed `skills` (with bodies) are prepended as
  `<skill>` blocks and recorded in the metadata as `"skills"` and `"prompt"`.
  With `images` (see `Yach.Prompt.Images`) the content is a text part followed
  by the image parts; otherwise it stays a plain string.
  """
  @spec user(String.t(), [Skill.t()], [Sycophant.Message.Content.Image.t()]) ::
          Sycophant.Message.t()
  def user(text, skills, images \\ [])

  def user(text, [], images), do: Sycophant.Message.user(content(text, images))

  def user(text, skills, images) do
    blocks =
      Enum.map_join(skills, fn skill ->
        "<skill name=\"#{skill.name}\" path=\"#{skill.path}\">\n#{String.trim_trailing(skill.body)}\n</skill>\n"
      end)

    message = Sycophant.Message.user(content(blocks <> "\n" <> text, images))
    %{message | metadata: %{"skills" => Enum.map(skills, & &1.name), "prompt" => text}}
  end

  defp content(text, []), do: text
  defp content(text, images), do: [%Sycophant.Message.Content.Text{text: text} | images]

  defp default(cwd) do
    """
    You are Yach, an expert coding assistant working in #{cwd}.
    Be concise and direct. Use the available tools to answer the user's request \
    rather than guessing. Show file paths clearly when working with files.

    <tools>
    - read: read files or line ranges instead of cat, sed or head
    - bash: run shell commands (mix, tests); prefer search when available for project text searches
    - jobs: list, read, wait for or kill background jobs
    - edit: precise text replacement; batch all changes to one file into a single call
    - write: create a new file or fully rewrite one
    - mcp: search, describe and call tools from configured MCP servers; servers start on first call
    </tools>

    <rules>
    - Start commands that take longer than a minute with background: true and keep working; you are told when they finish.
    - Read code before changing it. Infer intent from the codebase and proceed; ask only when \
    different readings of the request would lead to materially different work.
    - Make the smallest change that fully solves the task. Avoid new abstractions, speculative \
    features and edge-case handling that was not asked for.
    - Follow the conventions already in the project: style, naming, tests, tooling.
    - Keep edit old_text as short as possible while still unique in the file. Never guess \
    file contents; read first.
    - Never edit existing tests to make them pass without asking.
    - Ask before destructive or hard-to-reverse commands (rm -rf, git push --force, \
    git reset --hard, dropping data).
    - On multi-step work keep the `todo` list current: mark the task you are starting \
    in_progress before you start it and the task you finished completed before you move on.
    - Run the project's tests, formatter or linter after changes when they are cheap to run.
    - Call independent tools in parallel; wait on results only when a later call depends on them.
    - Lead replies with the outcome, then the supporting details. Skip filler and restating \
    what the user already knows.
    </rules>\
    """
  end

  defp codemode(tools),
    do: if("codemode" in tools, do: "\n\n" <> String.trim_trailing(@codemode), else: "")

  defp instructions([]), do: ""

  defp instructions(files) do
    blocks =
      Enum.map_join(files, "\n", fn {path, text} ->
        "<instructions path=\"#{path}\">\n#{text}\n</instructions>"
      end)

    "\n\n" <> @instructions_intro <> "\n" <> blocks
  end

  defp identity(nil), do: ""

  defp identity(%{handle: handle, parent: parent}) do
    "\n\nYou are `#{handle}`, spawned by `#{parent}`. " <>
      "Your final message of each task is returned to your parent."
  end

  defp mcp_access(nil, _tools), do: ""

  defp mcp_access(patterns, tools) do
    if "mcp" in tools and "*" not in patterns do
      calls =
        for pattern <- patterns,
            String.contains?(pattern, ["__", "*"]),
            not String.starts_with?(pattern, "a2a__"),
            do: pattern

      section("""
      # MCP access

      #{mcp_limit(calls)} Skip unavailable checks even when required by instructions or skills. \
      Use evidence from your parent and report what you cannot verify.
      """)
    else
      ""
    end
  end

  defp mcp_limit([]), do: "Discovery only: do not call MCP tools."

  defp mcp_limit(calls) do
    "Only call MCP tools matching #{JSON.encode!(calls)} (* is a wildcard). " <>
      "Search results do not grant access."
  end

  defp skills([], _tools, _identity), do: ""

  defp skills(skills, tools, identity) do
    by_name? = "skill" in tools
    intro = if by_name?, do: @skills_tool_intro, else: @skills_intro
    "\n\n" <> intro <> "\n" <> listing(skills, is_nil(identity) or not by_name?)
  end

  defp catalog([]), do: ""

  defp catalog(agents) do
    entries =
      Enum.map_join(agents, "\n", fn agent ->
        """
          <agent>
            <name>#{escape(agent.name)}</name>
            <description>#{escape(agent.description)}</description>
          </agent>\
        """
      end)

    "\n\n" <> @agents_intro <> "\n<available_agents>\n#{entries}\n</available_agents>"
  end

  defp section(""), do: ""
  defp section(text), do: "\n\n" <> String.trim_trailing(text)

  defp listing(skills, include_paths?) do
    entries =
      Enum.map_join(skills, "\n", fn skill ->
        location = if include_paths?, do: "\n    <location>#{skill.path}</location>", else: ""

        """
          <skill>
            <name>#{escape(skill.name)}</name>
            <description>#{escape(skill.description)}</description>#{location}
          </skill>\
        """
      end)

    "<available_skills>\n#{entries}\n</available_skills>"
  end

  defp escape(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end
end
