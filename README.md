# Yach

Yach is a headless, supervised session runtime for AI-assisted development. Its north star is resilient, resumable sessions with isolated tools and clients that subscribe to events instead of owning the runtime.

## Tests

```sh
mix test
ANTHROPIC_API_KEY=... OPENAI_API_KEY=... CONTEXT7_API_KEY=... mix test --only integration
```

Live integration tests are skipped for providers without a configured key. They call paid provider APIs; the default suite uses Mimic and needs no network.

## Local install

Build a self-contained release and link it onto your `PATH`:

```sh
MIX_ENV=prod mix release yach --path ~/.yach/install --overwrite
ln -sfn ~/.yach/install/bin/yach-tui ~/.local/bin/yach
```

`yach` then opens a session in the current directory from any path, without the checkout or Mix. Commands and MCP servers inherit your toolchain paths, not the release's bundled Erlang paths or launcher variables. The launcher resolves its own symlink, so re-run the two commands to upgrade and keep the link. State stays in `~/.yach`, so the release and `mix yach` share sessions, skills and plugins. `mix yach.plugins` remains a Mix task; the release ships only the client.

## TUI walkthrough

Export `ANTHROPIC_API_KEY` or `OPENAI_API_KEY` (or sign in with `/login` once it is running, see [Sign-in](#sign-in)), then run from the repository root or with the installed `yach`:

```sh
mix yach
```

A new session takes its model, permission mode and reasoning effort from the `defaults.*` [settings](#settings) when set, otherwise from the most recently used session; the first run falls back to the first model available for your keys and to ask. `--model openai:gpt-4o-mini` overrides that, `--cwd dir` points a new session at another project, `--resume SESSION_ID` reopens a saved one with the model it last used and `--continue` reopens the most recently used session of the current directory (or `--cwd`). While the TUI runs, logs go to `~/.yach/logs/tui.log`.

- **Prompt:** type and press Enter. Shift-Enter or Alt-Enter inserts a newline; pasting multi-line text works. Up and Down recall the session's earlier prompts (also after `/resume`) and the commands you sent since attaching, like a shell; Down past the newest one gives back what you were typing. In multi-line text they move the cursor until it reaches the first or last line. Try `add a @doc to Yach.Session.status/1` and watch the `read` and `edit` calls appear, then check `git diff`.
- **Images:** name an image file in the prompt (or drag it into the terminal, which pastes its path) and it goes to the model as a picture: `what is wrong in ./shot.png`. PNG, JPEG, GIF and WebP up to 5 MB, absolute, `~` or relative to the session's cwd. The transcript shows it under the prompt, as pixels in terminals with Kitty, Sixel or iTerm2 graphics and as half blocks elsewhere. The model can also open images itself with the `read` tool, same formats and limit; the picture follows the turn's tool results as a message and shows in the transcript the same way.
- **Steering:** prompts sent while a turn runs are queued above the input and join the turn as soon as the running tool calls finish, before the next model request, so the model reads them mid-task. If the turn ends first, the next queued prompt starts a new turn and the rest join it.
- **Focus:** Tab moves from the input to the transcript (Up/Down/PageUp/PageDown select, Enter expands a tool call or reasoning block), then to the [diff panel](#settings) when it is shown (Up/Down/PageUp/PageDown scroll), then to the queue when it is not empty (Delete or Backspace removes the selected prompt), then back to the input. Esc returns to the input.
- **Vim mode:** see [Vim mode](#vim-mode).
- **Mouse:** the wheel scrolls the transcript, or the diff panel when the pointer is over it, and dragging the scrollbar on the right edge jumps through the history. Dragging over the transcript selects text and copies it to the clipboard on release, with `pbcopy` on macOS, `wl-copy`, `xclip` or `xsel` on Linux, or an OSC 52 escape when none is available (over SSH, for example). To use the terminal's own selection instead, hold Shift (Option in iTerm2).
- **Permission mode:** Shift-Tab or `/permissions-mode` cycles ask (dim), auto (yellow) and yolo (red) in the status line; `/permissions-mode auto` sets one directly. Start with `--mode`, or set `defaults.mode` in `/settings` for fresh sessions. A new session otherwise reuses the mode of the last one; `/new` and `/fork` inherit it.
- **Cancel:** Esc in the input cancels the running turn; queued prompts are kept.
- **Questions:** the model's `ask_user_question` calls open one panel per question right below the input box, shrinking the transcript instead of covering it. Up/Down move, Space toggles an option in a multi-select, Enter answers, the last row lets you type your own answer and Esc cancels the tool call.
- **Reasoning:** model thinking stays in the transcript (also when resuming) as a collapsed block. Ctrl-T or `/thinking` hides or shows all of it; the status line says `thinking hidden` while it is off.
- **Task list:** when the model plans multi-step work, its `todo` tool keeps a list above the input box: a `tasks 2/5 done` header, the task in progress in cyan, pending tasks dim and finished tasks in green with a `✓`. The list is stored with the session, so `/resume` brings it back.
- **Background jobs:** `bash` and `codemode` can run without blocking. The status line shows `jobs <n>` while jobs run; finished jobs appear as header-only notices. See [Background jobs](#background-jobs) for controls and limits.
- **Version control:** the status line shows the repository the session runs in: `git <branch>` or `jj <bookmark>` (the change id when no bookmark is set), plus `±<n>` when files differ from the last commit. A colocated Jujutsu workspace reports as `jj`; a directory outside any repository shows nothing. It refreshes every few seconds while the TUI is attached and when a turn ends.
- **Changes:** while the repository has uncommitted changes, a `changes` panel docks beside the transcript with the diff against the last commit (`git diff HEAD` plus untracked files, or `jj diff`): each file's path with its `+added -removed` counts, then its hunks with additions in green and removals in red. It follows the same refresh as the status line, so it also shows changes made by `bash` commands or in your editor, and it always shows the root session's repository, also while you view an agent. `/diff` hides or shows it (the `tui.diff_panel` setting) and `tui.diff_panel_position` docks it `right`, `left`, `top` or `bottom`. It takes two fifths of the transcript and stays hidden when there is nothing to show or the terminal is too small for both (under 80 columns for a side dock, 10 transcript rows for top or bottom). At most 3000 diff lines are kept; a file cut short ends with `… diff truncated`, and binary files, untracked files over 256 KB and files past the cap show only their header.
- **Reasoning effort:** `/effort high` sets the session's effort (`none`, `minimal`, `low`, `medium`, `high`, `xhigh`), bare `/effort` cycles it and `/effort default` clears it so the provider default applies. It is persisted with the session, reused by a new session, inherited by `/new` and `/fork`, shown as `effort <level>` in the status line, and ignored for models LLMDB marks as non-reasoning. The auto-mode reviewer and compaction keep the provider default.
- **Commands:** `/models` picks a model for the current session from the providers you have keys for (type to filter, Enter to select; it is persisted with the session), `/new` starts a fresh session with the same model and directory, `/sessions` picks a saved session of the current project (sessions started in the same directory) and `/resume` one from any project, each row showing the session's first prompt (typing filters by it too), `/fork` picks an earlier message and opens a new branch from it, `/skills` (or `/skill`) opens a filterable skill popup (Space turns a skill on or off, Enter arms the selected one, Esc closes it), `/skill <name>` arms one so the next prompt carries its instructions, `/tools` opens a filterable popup listing the tools the session can call with their descriptions (Esc or Enter closes it), `/usage` opens your token and cost history across sessions (←/→ switches between Day, Model and Project, ↑/↓ cycles today, 7d, 30d and all, Esc closes; ChatGPT- and Claude-plan usage is shown as a separate plan cost, `≥` marks totals with unpriced calls, and history starts from the version that introduced `/usage`), `/panels` views, activates or deactivates [panels](#panels), `/diff` hides or shows the diff panel, `/thinking` toggles reasoning, `/settings` views and changes [settings](#settings), `/codemode` turns the script tool on or off (see [Codemode](#codemode)), `/quit` (or Ctrl-C) restores the terminal and exits.
- **Skills:** folders with a `SKILL.md` (frontmatter `name` and `description`, then markdown) under `<project>/.yach/skills`, `<project>/.agents/skills`, `~/.yach/skills` or `~/.agents/skills`, in that precedence. Every request lists them in the system prompt; the model loads one with the `skill` tool (by name), or by reading its `SKILL.md` when an agent's tool allowlist leaves `skill` out, and the transcript shows `skill loaded: <name>` whether the model or `/skill` loaded it. Skills turned off in `/skills` stay on disk but are left out of the system prompt and cannot be armed until they are turned back on.
- **AGENTS.md:** `~/.yach/AGENTS.md` and, once the project is trusted, `<project>/AGENTS.md` are re-read on every request and appended to the system prompt, global first.

To check recovery, start the TUI under a node name with `elixir --sname yach -S mix yach --model ...`, then connect a second shell with `iex --sname observer --remsh yach@HOST` (use the host part of `node()` from that shell) and kill the session server:

```elixir
[%{id: id} | _] = Yach.Sessions.list()
Process.exit(Yach.Session.Registry.whereis({:server, id}), :kill)
```

The TUI shows `session recovered` and the next prompt works without restarting. Queued prompts and background job or agent results that were waiting for the next model request are saved as they arrive, so the restarted session delivers them and runs the queue. The same applies when a stopped session is resumed. `Yach.Sessions.list/0` returns the most recently updated session first, so this targets the session you are using.

## Sign-in

`/login` lists the ChatGPT and Claude Pro/Max subscriptions and the API-key providers; `/logout` lists the ones you are signed in to. Picking an API-key provider asks for the key and stores it in the OS keychain, where it wins over the provider's environment variable.

Picking a subscription opens its sign-in page in your browser and waits up to 10 minutes for the redirect back to a loopback port. Over SSH, open the printed URL anywhere and paste the address the browser ended on with `/login <url>`. Tokens are stored owner-only in `~/.yach/auth/` and refresh on their own; a refused refresh signs you out and the next request asks you to `/login` again. A sign-in moves a session whose model has no credentials to the plan's first model.

**Claude Pro/Max** adds the Anthropic models to `/models` as `claude:<model>` specs, labeled `(Claude plan)`, next to any `anthropic:` API-key models. The sign-in message names the plan Anthropic reports (for example `claude_max, rate limit default_claude_max_20x, subscription active, extra usage off`). Requests are sent the way Claude Code sends them, which is what makes Anthropic bill them to the plan: a Bearer token, the Claude Code beta flags and `claude-cli/<version>` user agent, and a system prompt led by an `x-anthropic-billing-header` block and the Claude Code identity sentence. Yach's default prompt drops its own name ("You are Yach, ...") on this route.

Anthropic only lets newer models run when the reported Claude Code version is recent enough. Yach bundles a recent version, and when Anthropic rejects a request as `claude_code_version_too_old` it resends it once at the version the error names and keeps that version until the VM stops. To pin the version, set `YACH_CLAUDE_CODE_VERSION=2.1.323` (a bare `X.Y.Z`; check `npm view @anthropic-ai/claude-code dist-tags`). A pinned version is sent as is and never raised, so if it is too old the error ends with a `[yach]` hint telling you which version to set.

## Settings

`/settings` opens the settings grouped into tabs by key prefix (Defaults, Tools, Jobs, Model, Compaction, Prompt cache, Team and TUI); ←/→ or Tab switches tabs, and typing searches every tab by key or description. Values are coloured by type, changed ones are marked with a yellow dot and shown next to their default, and each tab shows how many of its settings you changed. Enter flips an on/off setting or cycles a choice, and for anything else it closes the list and puts `/settings <key> <current value>` in the input to edit. Delete resets the selected setting. `/settings <key> <value>` sets one directly, and `/settings <key> default` resets it.

| Key | Default | What it does |
|---|---|---|
| `defaults.model`, `defaults.mode`, `defaults.effort` | unset | model, permission mode and effort for new sessions; unset reuses the last session's |
| `defaults.reviewer_model` | unset | auto-mode reviewer model |
| `tools.timeout` | 5m | deadline of one tool call |
| `tools.output_max_lines`, `tools.output_max_bytes` | 2000, 50000 | tool output kept, from the tail |
| `tools.codemode` | off | the [codemode](#codemode) tool |
| `jobs.timeout` | 30m | deadline of a [background job](#background-jobs) |
| `model.retries` | 3 | retries of a model request after a rate limit, server error, timeout or connection failure, waiting 2s, 4s, 8s (or the provider's `retry-after`); each retry shows the error in red, and 0 fails the turn at once |
| `compaction.threshold` | 0.8 | compact when context reaches this share of the window |
| `compaction.tail_tokens` | 20000 | recent tokens compaction keeps verbatim |
| `prompt_cache.*` | | see [Prompt cache](#prompt-cache) |
| `team.*` | | see [Agents](#agents) |
| `tui.show_thinking` | on | reasoning visible when the TUI starts |
| `tui.mouse_capture` | on | mouse scrolling and copy-on-select; turn off to use the terminal's selection without Shift |
| `tui.collapsed_result_lines` | 5 | lines a collapsed tool result shows |
| `tui.diff_panel` | on | the panel with the diff of uncommitted changes; `/diff` toggles it |
| `tui.diff_panel_position` | right | side of the transcript the diff panel docks on: `right`, `left`, `top` or `bottom` |
| `tui.vim_mode` | off | [vim keys](#vim-mode) for editing the prompt, moving between panes and copying |

Settings are stored in `~/.yach/settings.exs`, which holds only the values you changed as a nested keyword list:

```elixir
[compaction: [threshold: 0.7], jobs: [timeout: "1h"], tui: [show_thinking: false]]
```

Durations are written like `90s`, `5m`, `1h` or `4m30s`. You can edit the file by hand. It is read as data and never run, so only literal values work. The file is re-read when `/settings` opens, and a mistyped key or invalid value is ignored and reported there. `/settings` rewrites the file without its comments, but keeps entries it does not understand. Tool and job timeouts apply to sessions started or resumed afterwards, `tui.mouse_capture` and `tui.show_thinking` on the next launch, and everything else right away. The tool descriptions the model sees pick up new output limits on restart.

### Vim mode

With `tui.vim_mode` on, the input starts in insert mode, where typing works as usual. The status line shows the mode (`INSERT`, `NORMAL`, `VISUAL` or `V-LINE`). Pickers, dialogs and `/usage` keep their usual keys.

- **Input:** Esc enters normal mode. `h` `l` `w` `b` `e` `0` `^` `$` move, and `j` `k` move between lines or, on the first and last line, browse earlier prompts like Up and Down. `x` `dd` `D` `cc` `C` delete, `i` `a` `I` `A` `o` `O` insert, `p` `P` paste the last yank after or before the cursor, `u` undoes and Ctrl-r redoes. Enter sends the prompt and returns to insert mode. Esc in normal mode cancels the running turn. Deleted text is not yanked.
- **Panes:** in normal mode, Ctrl-w `h` `j` `k` `l` moves the focus to the transcript, diff panel, queue or input on that side, and Ctrl-w `w` cycles like Tab. Ctrl-w `H` `J` `K` `L` docks the diff panel left, bottom, top or right (it sets `tui.diff_panel_position`).
- **Transcript:** `j` `k` select messages, Ctrl-d and Ctrl-u page, `gg` and `G` select the first and last, Enter expands. `yy` copies the selected message, or a tool call's result, to the clipboard and the yank register.
- **Visual mode:** `v` in the transcript starts a selection at the selected message, or on the bottom row; `V` selects whole rows. `h` `j` `k` `l` `0` `$` `gg` `G` move within the visible rows, `y` copies like a mouse selection and Esc cancels. Any other key ends the selection first.
- **Diff panel and queue:** `j` `k` scroll or select, Ctrl-d and Ctrl-u page, `gg` and `G` jump to the ends of the diff, and `dd` removes the selected queued prompt.

There are no counts, text objects or `:` commands. The selection covers what is on screen, so content that scrolls in while a turn runs moves under it.

## Agents

**General Purpose** (`general-purpose`) is built in, so no agent files are needed.
Use `/agent general-purpose <task>` or spawn it with the `agents` tool. It uses
the main session's current model and reasoning effort at spawn time, with the
main session's live permission mode. Nested spawns keep any stricter parent
permission mode, tool allowlist and delegation limits. From the main session it
can delegate to any currently available agent, within the normal team limits.
History is separate by default; the tool's `context: fork` copies context.

`Yach.Agents.list/2` discovers `*.md` files in `<project>/.yach/agents`,
`<project>/.agents/agents`, `~/.yach/agents`, then `~/.agents/agents`.
Ready plugins may list source-relative folders under manifest `"agents"`; their definitions come after home folders, just like plugin skills. Built-in definitions come last, so a file named by frontmatter `name: general-purpose` can override the built-in; overrides use the normal definition settings and inheritance rules.
Project folders are included only after trust is granted. The first definition
with a given frontmatter `name` wins, regardless of filename. Definitions are
re-read on each lookup; invalid files are skipped with a warning naming the path
and invalid field.

```markdown
---
name: researcher
description: Investigates code and reports findings
display_name: Researcher
color: "#00afaf"
model: anthropic:claude
effort: high
mode: ask
max_turns: 12
tools: "*, codebase-memory-mcp__search_graph"
allowed_subagents: [reviewer]
isolation: none
idle_timeout: 5m
budget_warning: 0.7
---
You investigate the codebase and report your findings.
```

`name` and `description` are required non-empty strings. The Markdown body is the
system prompt. Other fields are optional and unknown keys are ignored. `tools`
(default `["*"]`) and `allowed_subagents` (default `[]`) accept YAML string lists
or comma-separated strings; entries are trimmed. `model` uses `provider:id`;
`effort` uses `none`, `minimal`, `low`, `medium`, `high` or `xhigh`; `mode` uses
`ask`, `auto` or `yolo`. `color` is a quoted `"#rrggbb"` hex color (unquoted, YAML reads `#` as a comment),
shown as the background of the agent's name in the root's agents widget.
`max_turns` is a positive integer, `isolation` is `none` (default) or `workspace`,
`idle_timeout` is a positive integer followed by `s`, `m` or `h` (parsed to
milliseconds), and `budget_warning` is a float strictly between 0 and 1.
Omitted scalar options remain `nil`. `isolation: workspace` is accepted in
definitions, but spawning such an agent is refused until workspace isolation
ships. An agent idle for its `idle_timeout`, the lower of the frontmatter and
config values (config default 5 minutes), is stopped with its descendants unless one of them is still
working or it has a running background job; it then waits for its next idle
period. Roots never time out. A
stopped agent is resumed from `/agents`.

Use `/agent <name> <task>`, for example `/agent engineer fix the flaky test`,
to spawn from the current session and receive its handle. `/team <text>` posts
as `operator` from either the root or a teammate's session, wakes nobody, and is
read by each member at its next model request. The model uses the
`agents` tool: `spawn` takes `agent`, `task` and optional `context` (`fresh`, the
default, or `fork` to inherit history); `list` shows the whole team, root first,
then each agent with its parent, status and definition description; `wait` takes a
non-empty `handles` list and returns results or still-running handles before the
call deadline; `stop` takes a `handle` and stops it and its descendants; `log`
takes a `handle` and returns that agent's full persisted chat log once it has no
task in flight (tool results cut to 2000 characters, the log capped like other
tool output). Handles are scoped to the team; only `wait`, `stop` and `log` are
limited to the caller's descendants.
The `agents` tool is always available to agents, regardless of their tool allowlist
or `allowed_subagents`. An empty `allowed_subagents` still forbids spawning.

`send` takes `to` (a handle, `parent` or `root`) and `text`. Direct messages wake
idle recipients and arrive as `[message from <from>]`. Sending to your own child
is a follow-up: its result reports back to you. `post` takes `text` and posts to
the team channel as `[team post from <from>]`, without waking anyone; teammates
see posts at their next model request.
A session resumed after its agents died before reporting (for example with the
VM) gets one `[<handle> interrupted: resume it from /agents]` notice per agent.
A resumed agent rejoins its running team, idle, and stops with its root.

In the TUI, `/agents` (or Ctrl-O) opens the team picker: the root first, then
each agent as `<handle> (<agent>) <status> $<cost>` (`$-` when unpriced), with
`under <parent>` for nested agents. Enter views the selected session, resuming a
stopped agent first, and Ctrl-X stops an agent and its descendants. While you
view an agent, the status line starts with a `root › <handle>` breadcrumb, its
transcript replaces the root's, and prompts you send steer that agent; Ctrl-B
returns to the root. Agent questions still reach you while you view any
session, labeled `[handle]`. Leaving the team with `/new`, `/resume` or `/fork`
while agents are running never blocks; after switching, a transcript line warns
`N agents still running in the previous team; their questions will fail until you return`.

Team limits are the `team.*` [settings](#settings): `depth` (3), `live` (8), `generating` (4), `max_hops` (6), `sends_per_turn` (5), `budget_warning` (0.8) and `idle_timeout` (5m).

The root is depth 1; live caps agents per team, and generating caps simultaneous
agent model requests (the root never takes a slot). Messaging is limited by
`max_hops` (6) and `sends_per_turn` (5); a post counts as one send. A message
is one hop past the highest-hop message its sender read in the current turn, so
each prompt starts back at hop 0. Loop-guard
errors reach the model unchanged, for example `loop guard: send limit` or
`loop guard: 7 hops`.
`max_turns` and `budget_warning` are per-agent settings; an agent's
`budget_warning` may be higher or lower than the 0.8 default.

`max_turns` counts model requests per task. Each request gets a step line; at
`budget_warning` the agent is told to wrap up, and its final step has tools
disabled. Exhausting the budget marks its result partial. Agent questions route
to the root, labeled with the handle. The permission ceiling is the strictest
mode up the parent chain; protected writes still require a human.

Tool allowlists accept exact names, `*`, and globs such as `server__*`.
A `server__*` pattern keeps the `mcp` proxy usable for `search`, `describe` and
`servers` across all servers, while proxied calls stay allowlisted. Listing
`mcp` alone allows no proxied calls.

Interactive `Yach.UI.confirm/3`, `input/3` and `select/4` requests target
`context.ui_server` when present, otherwise `context.server`. Their `:ui_request`
events include `agent: context[:handle]` (`nil` without a handle). Notices,
segments, widgets and URL requests continue to target `context.server`.

## Panels

Panels are status boards the model keeps above the input box while it works, such as a test board with the suite status, the failure count and a progress bar. They are shared by the whole team: the root and every agent it spawned read and update the same boards, and the root TUI shows them.

A **structure** is the reusable shape of a panel: a name (`[a-z][a-z0-9_-]{0,31}`), a title, an instruction telling the model what to keep in it, and 1 to 12 typed fields. Field types are `text` (up to 200 characters), `number` (with an optional `unit` such as `%`), `status` (`ok`, `warn`, `fail` or `pending`, coloured), `progress` (`{"current": n, "total": m}`, drawn as a bar), `list` (up to 20 strings), `gauge` (a percentage from 0 to 100), `sparkline` (up to 60 non-negative integers, oldest first), `bar_chart` (up to 10 `{"label": s, "value": n}` bars) and `table` (up to 10 rows of single-line strings; a table field declares 1 to 6 `columns`). Structures live in `~/.yach` per scope: `global` ones are visible everywhere, `project` ones only in that project once it is trusted, and a project structure hides a global one with the same name.

The model uses the `panel` tool: `define` (name, title, instruction, fields, `scope` defaulting to `project`) stores a structure, `activate` (name) turns it into a panel in the current session, `set` (name, `values` mapping field names to values, `null` clears a field) updates it and replies with every current value, `deactivate` (name) removes it, and `list` reports the active panels and the available structures. A panel keeps a snapshot of its structure, so redefining a structure changes nothing until the panel is activated again. Active panels and their values are stored with the session and come back on `/resume` and after recovery; `/new` and `/fork` start without active panels.

The system prompt lists each active panel with its title, instruction and fields, never its values, so the prompt cache stays warm across updates; the model reads values from `set` replies or `panel list`. In the TUI each active panel is a bordered block above the input, titled with the panel's title and last writer: the inline fields share its first row (`suite ok · failures 0 · progress ▰▰▰▱ 12/16`, cut to the width), and each set gauge, sparkline, bar chart and table gets rows of its own, drawn with the matching ratatui widget. Panels take at most half the screen; rows that do not fit are cut from the bottom. `/panels` opens a picker with the active panels first (Enter opens the full panel, one field per row with the last writer in the footer, Esc goes back; Ctrl-X deactivates) and then the available structures tagged with their scope (Enter activates). Panels are shown on the root view only; an agent's own view shows that agent's widgets.

## Permissions

Every effective tool call passes through Cedar permission rules after plugin hooks transform its arguments. Explicit `forbid` rules win over permits, including across files. With no matching rule the call asks for approval. This is a dispatch guard, not an OS sandbox.

- **ask** (default): choose **Allow once**, **Always allow** or **Deny**. Typing a free-text answer denies with that reason. With no attached client, a call requiring a dialog fails.
- **auto**: calls that would ask go to a read-only reviewer. A denial returns its rationale and an instruction not to work around it. Three consecutive denials, or ten in the last fifty reviews, stop the turn with `review_breaker`; a new prompt resets the counters. Reviewer failure falls back to the dialog within the same 120-second hook budget.
- **yolo**: bypasses all permission checks, including explicit forbids and protected-file prompts. Use only when you intend unrestricted tool execution.

Set a mode with `mix yach --mode auto`, `/settings defaults.mode auto`, `/permissions-mode auto`, or cycle with `/permissions-mode` or Shift-Tab. Modes persist on resume; `--resume ID --mode ask` overrides the saved mode. A new session starts from the mode of the last one unless `--mode` or the `defaults.mode` setting says otherwise, and `/new` and `/fork` inherit it.

### Rules and trust

Yach loads the shipped baseline, `~/.yach/permissions.cedar`, and `<project>/.yach/permissions.cedar` only after project trust. Files are checked on each call and recompiled when their modification time or size changes. Same-size saves within one filesystem timestamp second may remain cached until another edit changes that stamp. A broken file shows a red `rules broken` segment and its error in the next dialog; every non-denied call then requires a human or reviewer decision rather than silently falling back to the baseline.

The baseline asks for every `bash` call and for `edit`/`write` outside the resolved project root. Unresolvable paths are denied. MCP calls follow server confirmation settings and annotations. Other built-ins and plugin tools are allowed unless a user rule forbids them.

Example `permissions.cedar`:

```cedar
forbid (principal, action == Yach::Action::"call", resource == Yach::Tool::"bash")
when { context has command && context.command like "git push --force*" };

permit (principal, action == Yach::Action::"call", resource == Yach::Tool::"bash")
when { context.project == "/absolute/project" &&
       context has command && context.command like "mix test*" &&
       context has compound && !context.compound };
```

Always guard prefix shell rules with `context has compound && !context.compound` so chained commands, substitutions and redirects do not inherit approval. Compound detection is conservative, including quoted shell punctuation.

The schema is `apps/yach/priv/permissions/schema.cedarschema`: principal `Yach::Session`, action `Yach::Action::"call"`, resource `Yach::Tool`. Context always has `project`, `kind` (`builtin`, `mcp`, `plugin`) and JSON-string `arguments`. Optional attributes are `command`, `compound`, resolved `path`, `inside_project`, `path_error`, `protected`, `mcp_pass`, `agent`, `handle`, `parent_agent` and `isolated`. Use `context has <attribute>` before accessing an optional attribute.

For example, deny a tool to a named agent:

```cedar
forbid (principal, action == Yach::Action::"call", resource == Yach::Tool::"bash")
when { context has agent && context.agent == "researcher" };
```

**Always allow** appends a validated exact-match rule to the global file, scoped to the current project: an exact shell command, resolved write path, or MCP tool name. Use the up/down keys to select it and Enter to confirm; the text underneath describes the option. In auto mode, it appears when the reviewer asks a human, but reviewer approvals do not save rules. Compound commands and protected writes offer no persistent approval. If saving fails, the call is allowed once and a notice reports the failure. Generated rules never use shell prefixes.

### Protected files and reviewer

Outside yolo, `edit` and `write` targeting Yach control files require a human even if a permit matches: `permissions.cedar`, `plugins.exs`, `mcp.exs`, `auto_review.md`, and `AGENTS.md` under global or project `.yach`, plus `~/.config/mcp/mcp.json` and `<project>/.mcp.json`. Case-only variants are conservatively protected too. This does not detect writes through `bash`; those rely on the rules and reviewer risk policy.

The reviewer receives a compacted untrusted transcript and the pending action, may use only `read`, and has at most four tool rounds and 60 seconds. The `defaults.reviewer_model` setting overrides its model; otherwise a signed-in ChatGPT plan uses `chatgpt:codex-auto-review`, falling back to the session model when no plan is available. Replace the shipped risk policy with `~/.yach/auto_review.md`. This replaces the whole prompt: retain the shipped policy's untrusted-transcript instructions and JSON output contract in your override. The reviewer may read any file the main agent can read, and its model provider receives that content. It is not a sandbox and can still be misled by untrusted content.

Decisions are recorded in tool-result `metadata["permission"]` (`outcome`, `by`, `policies`, `rationale`) and the `[:yach, :permissions, :decide]` telemetry span, without tool arguments in telemetry. `safety: false` in `plugins.exs` still removes the core permission hook entirely so a plugin can replace it.

## Prompt cache

Each session sends a stable prompt cache key, so consecutive turns read the provider's cache instead of paying for the whole prompt again. Cache behaviour comes from the `prompt_cache.*` [settings](#settings): `keepalive_window` (15m, `0s` disables pings), `keepalive_interval` (4m30s), `retention.anthropic` and `retention.openai` (unset).

Retention is sent on every request to `anthropic:` or `openai:` models, and `claude:` models use the Anthropic value. `chatgpt:` models ignore it, because the ChatGPT plan route does not accept a retention setting. Anthropic accepts `5m`, `1h` or `none` (caching off) and OpenAI `in-memory` or `24h`; an OpenAI model that does not support the value fails its requests. Anthropic `"1h"` cache writes cost 2x the input price instead of 1.25x. Any configured retention turns keepalive pings off for that provider.

After a completed turn, an idle root session sends a keepalive request every `keepalive_interval` until `keepalive_window` has passed (by default at 4.5, 9 and 13.5 minutes), so the cache is still warm when you come back. A ping replays the session's exact prompt plus one short user message that is never persisted or shown, and it is cancelled as soon as the provider starts streaming. Each ping costs a cache read of the prompt, a cache write of the last reply plus the ping message, and the output produced before the first streamed chunk; on reasoning models that can include hidden reasoning tokens. A new prompt, compaction or job notice cancels a pending ping, and a ping that fails stops keepalive until the next completed turn. Team agents are never pinged. Pings run `before_model` hooks like any model request, count against ChatGPT and Claude plan limits, and are not recorded in `/usage`. Set `prompt_cache.keepalive_window` to `0s` to turn them off.

The status line shows `cache warm` after each model response and switches to `cache cold` once the cache is expected to have expired: 5 minutes after the last request, or the configured retention. It is an estimate; the provider decides when an entry is evicted. Sessions with retention `"none"` show no indicator.

## Background jobs

Set `"background": true` on `bash` or `codemode` to run a command or script without blocking. The result gives a session-local job id such as `"j1"`. Commands expected to take longer than a minute should run in the background; the job timeout is the `jobs.timeout` setting, 30 minutes by default. A background codemode script runs as a whole under the job timeout, but each of its nested calls is still capped by the tool timeout (the `tools.timeout` setting, 5 minutes by default). Nested calls, including `jobs`, run as `<job id>/<n>` and are listed in the finish notice's `metadata["nested_calls"]`. Background calls use the same hooks, permission rules and project trust checks as foreground calls; they are not sandboxed.

Use the `jobs` tool with `"action": "list"`, or `"output"`, `"wait"` or `"kill"` with an `"id"`. `wait` returns before the call's deadline even if the job is still running; output is capped like foreground `bash` output. A `wait` or `kill` result means no separate notice for that job. Otherwise, a finished job posts a notice with its output to the session. If a turn is running, the notice goes with its next model request; if the session is idle, the runtime starts a turn with it. The TUI shows only the notice header, and `jobs <n>` in the status line counts running jobs.

In the TUI, `/jobs` lists the viewed session's jobs, newest first, with their status, age and command. Enter opens a job's output (type to filter its lines, Esc goes back to the list) and Ctrl-X kills a running job. A job you kill does not wake the model: it gets the usual `[job <id> finished: killed]` notice with its next turn.

Jobs die with the session and are reported as `[job <id> interrupted: ...]` on resume or fork if they were still running. For `bash` jobs, kill, job timeout and session shutdown send SIGTERM to the job's process tree (the shell and its descendants). Processes that detach (`setsid`, `nohup &`, double fork) can survive, and commands that ignore SIGTERM keep running. `codemode` jobs are stopped through the session's task supervisor; shells started by a script's nested foreground `bash` calls are not killed with it. A VM killed with `kill -9` leaves job processes behind.

## Codemode

`/codemode on` adds a `codemode` tool that lets the model write an Elixir script which calls the other tools, so it can chain calls and filter large output before any of it reaches the context. While it is on, the system prompt tells the model when to use it (dependent calls, large output to filter, a summary over many items) and to keep calling tools directly, in parallel, when it wants to read their full output, with a short example. It is off by default, the choice is saved as the `tools.codemode` setting for every session, `/codemode off` removes the tool from the next request and bare `/codemode` toggles it.

Scripts run in a [Dune](https://hexdocs.pm/dune) sandbox: pure Elixir only (including the `Path` functions that only handle strings, such as `basename` and `join`), no files, processes or network, with a reduction and memory cap and the tool's deadline. The only way out is `Tools.call("name", %{"arg" => value})`, which returns the tool's text output or ends the script with the tool's error, `Tools.try_call`, which takes the same arguments and returns `{:ok, text}` or `{:error, message}` so the script can go on after a failure, and `Tools.many([{"name", args}, ...])`, which runs several calls at once, up to one per CPU scheduler at a time, and returns `{:ok, text}` or `{:error, message}` per call in order. Nested calls appear in the transcript as `<call id>/<n>`, pass through hooks and permission rules exactly like direct calls, and cannot run `codemode`. A skill loaded or an image read by a nested call is reported and sent to the model as it is for a direct call. The model receives the script's stdout followed by `=> <last value>`, capped like `bash` output. Only the script's tool result is persisted; its nested calls are listed in that result's `metadata["nested_calls"]`.

## MCP servers

Yach reads MCP servers from two files per scope: `~/.yach/mcp.exs` and `~/.config/mcp/mcp.json` for every session, plus `<project>/.yach/mcp.exs` and `<project>/.mcp.json` once the project is trusted (both name commands to run, so trust gates reading them). On an id clash `mcp.exs` wins. `.mcp.json` uses the usual `mcpServers` format with stdio and `type: "http"` entries; a value written exactly as `${NAME}` or `${NAME:-default}` is read from the environment when the server starts. A stdio server runs in its scope directory (the project root, or your home directory for global servers) unless `mcp.exs` sets `cwd:`, which is relative to that directory; a relative command such as `./bin/srv` resolves against the server's working directory.

```elixir
%{
  servers: [
    codebase_memory: [
      transport: {:stdio, command: "codebase-memory-mcp", args: ["serve"]},
      direct_tools: ["search_graph"],
      confirm: :none
    ],
    context7: [
      transport: {:http, url: "https://mcp.context7.com/mcp",
                  headers: %{"CONTEXT7_API_KEY" => {:env, "CONTEXT7_API_KEY"}}},
      lifecycle: :keep_alive
    ]
  ]
}
```

- **The `mcp` tool:** the model sees one `mcp` tool for all servers. It takes one action per call: `search` (words or `/regex/`), `describe` (a tool name, returns its schema), `call` (a tool name plus `args`) and `servers`. Tool names are `<server>__<tool>`; hooks, the safety prompt and the transcript see that inner name, never `mcp`.
- **`direct_tools`:** tools listed here are also registered on their own, so the model can call them without searching. They show up in `/tools`.
- **`confirm`:** `:destructive` (default) asks before a tool unless the server marks it read-only or non-destructive; `:all` always asks; `:none` never does.
- **`lifecycle`:** servers start on their first call and stop after `idle_timeout` (default 10 minutes); `:keep_alive` keeps one running. Tool lists are cached in SQLite, so search works with nothing running. Other options: `call_timeout` (60 s), `start_timeout` (30 s), both capped by the session's tool timeout.
- **Server diagnostics:** stdio servers append stderr to `~/.yach/logs/mcp.log` instead of printing over the terminal UI. Stdout remains the MCP protocol stream; connection failures still appear in `/mcp`.
- **`/mcp`:** opens a filterable popup showing each server's scope, status, tool count and warnings without adding list output to the transcript (Esc or Enter closes it); `ctrl+r` reconnects the selected server, `ctrl+f` refreshes its tools and `ctrl+l` signs in to or out of it. `/mcp reconnect <id>` restarts one, drops its cached tools and re-reads them; `/mcp refresh <id>` re-reads them while the cached ones stay usable. After a server's config changes, its previously cached tools stay searchable until the new list arrives.

### OAuth

HTTP servers that require OAuth (the MCP authorization spec) need no extra config: when a server answers 401 its status becomes **needs sign-in**, and calls to it fail with `sign-in required, run /mcp login <id>`. Yach never opens a browser on its own.

- **`/mcp login <id>`** opens the authorization URL in your browser and prints it. Yach registers itself with the server's authorization server (dynamic client registration), uses PKCE, and waits up to 10 minutes for the redirect on a loopback port. Over SSH, open the URL anywhere and paste the final redirect URL with `/mcp login <id> <url>`.
- **Tokens** are stored in the OS keychain, one item per server URL, so every declaration of the same URL (global or any project) shares the sign-in. They refresh on their own; a token the server rejects mid-call is refreshed and the call retried once. If the refresh is refused, the server returns to needs sign-in. A server asking for more scope also returns to needs sign-in, and the next `/mcp login` requests that scope.
- **`/mcp logout <id>`** deletes the stored sign-in and restarts the servers using that URL.
- **Pre-registered clients:** for servers without dynamic registration, set the client in config: `transport: {:http, url: "...", oauth: [client_id: "...", client_secret: {:env, "MY_SECRET"}]}` in `mcp.exs`, or `"oauth": {"clientId": "...", "clientSecret": "${MY_SECRET}"}` in `.mcp.json`. Register `http://127.0.0.1/auth/callback` (any port) as the redirect URI.
- A declaration with its own `authorization` header never uses OAuth. Without a usable keychain (for example Linux without a Secret Service), sign-in fails with the keychain's error.
