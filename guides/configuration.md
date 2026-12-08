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
| `tools.timeout` | 5m | deadline for one tool call; a `bash` call's own `timeout_s` kills its command after that many seconds and adds them to this deadline |
| `tools.output_max_lines`, `tools.output_max_bytes` | 2000, 50000 | how much tool output is kept, from the end; `bash` saves a cut output in full under `~/.yach/tmp/output` (never pruned, safe to delete) and names the file in the result |
| `tools.codemode` | off | the [codemode](codemode.md) tool |
| `tools.hide_secret_env` | off | leave variables whose name contains `KEY`, `SECRET` or `TOKEN` out of shell commands, so they do not show up in output the model reads; not a security boundary |
| `jobs.timeout` | 30m | deadline for a [background job](background-jobs.md) |
| `model.retries` | 3 | retries after a rate limit, server error, timeout or dropped connection, waiting 2s, 4s, 8s (or the provider's `retry-after`); 0 fails the turn at once |
| `compaction.threshold` | 0.8 | compact when the context reaches this share of the window; from half that share, the model also gets a line like `context: 61k of 128k tokens (47%), compaction at 80%` after tool results, which the TUI hides. The model can also compact earlier with its `compact` tool, passing a summary it writes; that runs before its next request, keeps the same recent tail and skips the summary request |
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
| `~/.yach/a2a.exs` | `.yach/a2a.exs` | [A2A agents](a2a.md) |
| `~/.yach/plugins.exs` | `.yach/plugins.exs` | [plugins](plugins.md) |
| `~/.yach/hooks.json` | `.yach/hooks.json` | [Claude Code-compatible hooks](#hooks) |

Yach also keeps its own state in `~/.yach`: the `yach.db` SQLite database
(sessions, usage, caches), `auth/` for sign-in tokens, `logs/`, and
`plugins/` for plugin builds.

### Project trust

Project files can run commands (MCP servers, plugins, hooks) or change what the model
is told and allowed to do, so Yach ignores them until you trust the project.
The first time you open a session in a directory that has any of them, the
client asks. Trust is tied to the directory path, not its contents.

## Hooks

Put a [Claude Code `hooks` object](https://code.claude.com/docs/en/hooks) in
`~/.yach/hooks.json` for all sessions, or in `<project>/.yach/hooks.json` for a
trusted project. Yach never reads `.claude` settings. These hooks coexist with
[Elixir plugin hooks](writing-plugins.md#hooks). Open or resume a session to
run its startup hooks. Yach does not wait for `SessionStart` or `SubagentStart`
handlers before accepting the first prompt. Turn-level configuration is
refreshed at the start of a new turn. Unsupported or malformed entries are
reported in the log.

```json
{
  "hooks": {
    "PostToolUse": [
      {
        "matcher": "Write|Edit",
        "hooks": [
          {
            "type": "command",
            "command": "\"$CLAUDE_PROJECT_DIR/.yach/hooks/lint.sh\"",
            "timeout": 20
          }
        ]
      }
    ]
  }
}
```

| Handler | Behavior |
|---|---|
| `command` | Runs a Bash command or, with `args`, an executable. Reads JSON from stdin and returns its result on stdout. `async: true` runs in the background and cannot veto or change the action. |
| `http` | POSTs the event as JSON and reads a JSON response. Only variables listed in `allowedEnvVars` are expanded in headers. |
| `prompt` | Evaluates `prompt` in a model request without tools. `$ARGUMENTS` inserts the event JSON. |
| `agent` | Evaluates the prompt in a bounded loop with Yach's `read` tool. |
| `mcp_tool` | Calls `tool` on a configured MCP `server`, with optional `input`. The call still goes through Yach's tool checks. |

Supported events: `SessionStart`, `UserPromptSubmit`, `PreToolUse`,
`PermissionRequest`, `PermissionDenied`, `PostToolUse`, `PostToolUseFailure`,
`PostToolBatch`, `Stop`, `StopFailure`, `SubagentStart`, `SubagentStop`,
`PreCompact`, `PostCompact`, and `PostModelSwitch`. Matchers accept exact names,
`|`- or comma-separated lists, regular expressions, and `*`. Tool matchers
recognize `Bash`, `Read`, `Write`, `Edit`, and `mcp__<server>__<tool>`. For
`if` filters, Yach supports `Tool` and `Tool(pattern)` with `*` wildcards on
the command or file path.

Portable `PreToolUse` hooks run before plugin hooks and can deny a call or
rewrite its input. A rewrite must still validate against the tool schema,
and `allow` never skips Yach's permissions. `PermissionRequest` hooks can
deny but cannot grant permission. A failed portable hook reports an error and
normally lets the action continue; set `onFailure` to `block` on an event
that can block. A command exit status of 2 is a blocking decision on those
events. Matching handlers run concurrently; a denial wins, and the first
configured rewrite wins (global before project).

The payload's `transcript_path` points to a temporary JSONL view of the
persisted conversation, with `type`, `uuid`, `parentUuid`, `sessionId`, and
text `message` fields. It is not Claude's internal transcript. PowerShell,
Claude-managed settings, `asyncRewake`, `CLAUDE_ENV_FILE`, and Claude plugin
or frontmatter hook discovery are not supported. Hooks can execute commands or send event
data to a network service, so review project hooks before granting trust.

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

`/skill` with no name opens a picker where Space turns a skill on or off. A disabled skill
stays on disk but is left out of the listing and cannot be armed. Each row shows how
often the skill was loaded by the model and by you, and when it was last loaded, or
`never`; the most loaded skills come first.
