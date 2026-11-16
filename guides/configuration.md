# Configuration

Yach has two kinds of configuration: settings you change from the client, and
files you drop in `~/.yach` or in a project.

## Settings

Run `/settings` to browse them. Settings are grouped into tabs by prefix;
Left/Right or Tab switches tabs and typing searches every tab. Changed values
are marked with a yellow dot next to their default.

- Enter flips an on/off setting or cycles a choice. For anything else it puts
  `/settings <key> <current value>` in the input for you to edit.
- Delete resets the selected setting.
- `/settings <key> <value>` sets one directly, `/settings <key> default`
  resets it.

| Key | Default | What it does |
|---|---|---|
| `defaults.model`, `defaults.mode`, `defaults.effort` | unset | model, permission mode and effort for new sessions; unset reuses the last session's |
| `defaults.reviewer_model` | unset | model for the auto-mode reviewer |
| `tools.timeout` | 5m | deadline for one tool call |
| `tools.output_max_lines`, `tools.output_max_bytes` | 2000, 50000 | how much tool output is kept, from the end |
| `tools.codemode` | off | the [codemode](codemode.md) tool |
| `jobs.timeout` | 30m | deadline for a [background job](background-jobs.md) |
| `model.retries` | 3 | retries after a rate limit, server error, timeout or dropped connection, waiting 2s, 4s, 8s (or the provider's `retry-after`); 0 fails the turn at once |
| `compaction.threshold` | 0.8 | compact when the context reaches this share of the window |
| `compaction.tail_tokens` | 20000 | recent tokens kept verbatim when compacting |
| `prompt_cache.*` | | see [Models and Sign-in](models-and-sign-in.md#prompt-cache) |
| `team.*` | | see [Agents](agents.md#limits) |
| `tui.show_thinking` | on | show reasoning when the client starts |
| `tui.mouse_capture` | on | mouse scrolling and copy-on-select; turn off to use the terminal's selection without Shift |
| `tui.collapsed_result_lines` | 5 | lines a collapsed tool result shows |
| `tui.diff_panel` | on | the diff panel; `/diff` toggles it |
| `tui.diff_panel_position` | right | `right`, `left`, `top` or `bottom` |
| `tui.vim_mode` | off | [vim keys](using-the-tui.md#vim-mode) |
| `plugins.<id>.*` | | settings declared by installed [plugins](plugins.md#plugin-settings); secrets among them go to the OS keychain, not the file |

### The settings file

Settings live in `~/.yach/settings.exs`, which holds only what you changed:

```elixir
[compaction: [threshold: 0.7], jobs: [timeout: "1h"], tui: [show_thinking: false]]
```

Durations look like `90s`, `5m`, `1h` or `4m30s`. You can edit the file by
hand. It is read as data and never executed, so only literal values work. A
typo or invalid value is ignored and reported the next time `/settings`
opens. Saving from `/settings` drops your comments but keeps entries it does
not recognise.

Most changes apply right away. Tool and job timeouts apply to sessions
started or resumed afterwards, `tui.mouse_capture` and `tui.show_thinking` on
the next launch, and new output limits reach the model's tool descriptions
after a restart.

## Files

| Global | Project | Purpose |
|---|---|---|
| `~/.yach/settings.exs` | | settings |
| `~/.yach/AGENTS.md` | `AGENTS.md` | instructions added to every request |
| `~/.yach/skills/`, `~/.agents/skills/` | `.yach/skills/`, `.agents/skills/` | [skills](#skills) |
| `~/.yach/agents/`, `~/.agents/agents/` | `.yach/agents/`, `.agents/agents/` | [agent definitions](agents.md) |
| `~/.yach/permissions.cedar` | `.yach/permissions.cedar` | [permission rules](permissions.md) |
| `~/.yach/auto_review.md` | | [reviewer policy](permissions.md#the-auto-mode-reviewer) |
| `~/.yach/mcp.exs`, `~/.config/mcp/mcp.json` | `.yach/mcp.exs`, `.mcp.json` | [MCP servers](mcp.md) |
| `~/.yach/plugins.exs` | `.yach/plugins.exs` | [plugins](plugins.md) |

Yach also keeps its own state in `~/.yach`: the `yach.db` SQLite database
(sessions, usage, caches), `auth/` for sign-in tokens, `logs/`, and
`plugins/` for plugin builds.

### Project trust

Project files can run commands (MCP servers, plugins) or change what the model
is told and allowed to do, so Yach ignores them until you trust the project.
The first time you open a session in a directory that has any of them, the
client asks. Trust is tied to the directory path, not its contents.

## AGENTS.md

`~/.yach/AGENTS.md` and, in a trusted project, `<project>/AGENTS.md` are
appended to the system prompt, global first. They are re-read on every
request, so edits apply to the next message.

## Skills

A skill is a folder with a `SKILL.md`: YAML frontmatter with `name` and
`description`, then Markdown instructions.

```markdown
---
name: release-notes
description: Draft release notes from the commits since the last tag
---
List the commits since the last tag, group them by type and write short,
user-facing release notes.
```

Yach looks in `<project>/.yach/skills`, `<project>/.agents/skills`,
`~/.yach/skills` and `~/.agents/skills`, in that order, then in plugins. The
first skill with a given name wins.

Every request lists the available skills by name and description. The model
loads one with the `skill` tool when it needs it, and you can arm one yourself
with `/skill <name>` so your next prompt carries its instructions. The
transcript shows `skill loaded: <name>` either way.

`/skills` opens a picker where Space turns a skill on or off. A disabled skill
stays on disk but is left out of the listing and cannot be armed.
