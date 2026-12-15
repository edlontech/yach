# Agents

A session can spawn other sessions, called agents, to work on part of a task.
The session you talk to is the root; it and every agent it spawns form a team.
Agents run in parallel, report back when done, and can message each other.

Agents share the working directory. Within one Yach runtime, `edit` and
`write` take turns on the same file, even through symlinks. Each `edit`
checks the latest contents. A later `write` still replaces the whole file.
Shell commands and external editors do not participate in this lock.
Use absolute paths for home-directory files. Like permission checks, `edit`
and `write` treat `~` as a literal directory name.

## Spawning an agent

One agent ships built in: **General Purpose** (`general-purpose`). It needs no
setup:

```text
/agent general-purpose find every caller of Yach.Session.status/1
```

You get back a handle for the new agent. The model can do the same thing with
its `agents` tool, which is how most agents get spawned.

General Purpose uses the root's current model, reasoning effort and permission
mode at spawn time. Spawned from the root, it may delegate to any available
agent. It starts with fresh history unless spawned with
`context: fork`, which copies the parent's conversation.

## Defining your own

Agents are Markdown files with YAML frontmatter. The body is the agent's
system prompt:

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
idle_timeout: 5m
budget_warning: 0.7
---
You investigate the codebase and report your findings.
```

Put the files in one of these folders. The first definition with a given
`name` wins, whatever the filename:

1. `<project>/.yach/agents`
2. `<project>/.agents/agents`
3. `~/.yach/agents`
4. `~/.agents/agents`
5. agent folders from [plugins](plugins.md)
6. the built-in definitions

Project folders count only once the project is trusted. Since built-ins come
last, a file with `name: general-purpose` replaces the built-in one. Files are
re-read on every lookup, so edits apply to the next spawn. A broken file is
skipped with a warning naming the path and the bad field.

### Fields

`name` and `description` are required. Everything else is optional, and
unknown keys are ignored.

| Field | Values | Meaning |
|---|---|---|
| `display_name` | string | name shown in the client |
| `color` | quoted `"#rrggbb"` | background of the agent's name in the agents widget (unquoted, YAML reads `#` as a comment) |
| `model` | `provider:id` | model to use |
| `effort` | `none` ... `xhigh` | reasoning effort |
| `mode` | `ask`, `auto`, `yolo` | permission mode |
| `max_turns` | positive integer | model requests allowed per task |
| `budget_warning` | float between 0 and 1 | share of `max_turns` at which the agent is told to wrap up |
| `tools` | list or comma-separated string, default `*` | tool allowlist |
| `allowed_subagents` | list or comma-separated string, default none | agents this one may spawn |
| `idle_timeout` | e.g. `90s`, `5m`, `1h` | stop the agent after this long idle |
| `isolation` | `none` | `workspace` is accepted but refused at spawn until workspace isolation ships |

Tool allowlists take exact names, `*`, and globs such as `server__*`. A
`server__*` pattern also keeps the `mcp` tool usable for searching and
describing, while proxied calls still follow the allowlist. Listing `mcp`
alone allows no proxied calls. Likewise `a2a__<id>` (or `a2a__*`) lets the
agent send to and cancel tasks of that [A2A agent](a2a.md) and keeps the `a2a`
tool usable for listing agents, reading cards and fetching tasks. The `agents` tool is always available, but an
empty `allowed_subagents` still forbids spawning.

Children with the `skill` tool get skill names and descriptions at startup.
Loading a skill by name returns its path and folder. Children without that tool
keep paths in the listing so they can use `read` when available.

When a child has restricted MCP access, its prompt explains which calls the
allowlist permits. Search results can include other tools. Pass any evidence
the child cannot collect itself in the task, such as a verified project ID and
index freshness. The child is told to skip unavailable checks and report what
it could not verify.

## The agents tool

The model coordinates the team with the `agents` tool:

| Action | Arguments | What it does |
|---|---|---|
| `spawn` | `agent`, `task`, optional `context` (`fresh` or `fork`) | start an agent, return its handle |
| `list` | | the whole team: root first, then each agent with parent, status and description |
| `wait` | `handles` | return as soon as one agent finishes, listing the others as still running; the rest report back on their own. An already received result reads `[already delivered]` |
| `stop` | `handle` | stop an agent and everything it spawned |
| `log` | `handle`, optional `last` | the agent's chat log, or only its last `last` messages; works while it runs |
| `send` | `to` (a handle, `parent` or `root`), `text` | direct message; wakes an idle recipient |
| `post` | `text` | post to the team channel without waking anyone |

`wait`, `stop` and `log` only work on the caller's own descendants. Sending to
your own child is a follow-up: its result comes back to you. Direct messages
arrive as `[message from <from>]`, posts as `[team post from <from>]`, and
teammates read posts at their next model request.

You can post too: `/team <text>` posts as `operator` from whichever session
you are viewing.

## Watching the team

`/agents` (or Ctrl-O) opens the team picker. It lists the root and then each
agent as `<handle> (<agent>) <status> $<cost>`, with `under <parent>` for
nested agents.

- Enter views the selected session, resuming a stopped agent first. Your
  prompts now go to that agent, and the status line shows `root › <handle>`.
- Ctrl-B returns to the root.
- Ctrl-X stops an agent and its descendants.

`/agents-view` opens a full-screen grid with one tile per running agent (the
root excluded). Each tile shows the agent's handle, status and live
transcript, with an input box below it. Tiles are added and removed as agents
start and stop, and the grid closes when none are left.

- Tab and Shift-Tab move between tiles.
- Enter sends the typed text to the focused agent as a prompt, queued if it
  is busy.
- PageUp and PageDown scroll the focused tile's transcript.
- Esc closes the grid.

Questions from any agent reach you wherever you are, labelled `[handle]`.

Leaving the team with `/new`, `/resume` or `/fork` never blocks. If agents are
still running, a warning says their questions will fail until you come back.

## Lifecycle

`max_turns` counts model requests per task, and each shows as a step line.
Step lines are kept in the agent's history so its prompt cache stays valid
from one request to the next.
At `budget_warning` the agent is told to wrap up, and its final step runs
without tools. Running out of turns marks its result partial.

Within one turn, the runtime emits `[:yach, :turn, :repeated_tools]` when a
sequence of one to four tool batches repeats with unchanged results. This is
telemetry only: no calls are skipped and the model receives no warning. The
measurements are `period` (in batches), `calls` and `errors` (in the latest
batch). Metadata contains only `session_id` and `turn_id`.

Parallel completion order and call IDs don't matter. Successful `read` calls
match by expanded path and returned text, even if the requested range changed.
Image results and explicit `jobs` or `agents` waits break the sequence.

An agent that sits idle for its `idle_timeout` (the lower of its own value and
`team.idle_timeout`) is stopped along with its descendants, unless one of
them is still working or it has a running background job. The root never
times out. A stopped agent can be resumed from `/agents`.

If the VM dies while agents are working, resuming the session gives one
`[<handle> interrupted: resume it from /agents]` notice per agent. A resumed
agent rejoins its team, idle, and stops with its root.

## Permissions

Agents never get more permission than their parent. The effective mode is the
strictest one up the parent chain, and nested spawns keep any stricter
allowlist and delegation limits from above. Protected file writes still need a
human. Questions and permission prompts from agents are routed to you.

Cedar rules can target agents by name through `context.agent`; see
[Permissions](permissions.md).

## Limits

Team limits are the `team.*` settings:

| Setting | Default | Meaning |
|---|---|---|
| `team.depth` | 3 | nesting depth, the root being 1 |
| `team.live` | 8 | agents alive per team |
| `team.generating` | 4 | agents making model requests at once (the root never takes a slot) |
| `team.max_hops` | 6 | how far a chain of messages may travel |
| `team.sends_per_turn` | 5 | messages and posts per turn |
| `team.budget_warning` | 0.8 | default `budget_warning` |
| `team.idle_timeout` | 5m | default idle timeout |

A message is one hop past the highest-hop message its sender read in the
current turn, and each of your prompts starts back at hop 0. When a limit
trips, the model sees the error as is, for example `loop guard: send limit`
or `loop guard: 7 hops`.
