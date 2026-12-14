# Permissions

Every tool call passes a permission check before it runs. The rules are
written in [Cedar](https://www.cedarpolicy.com), and plugin hooks run first,
so the check sees the final arguments.

The check is a guard on what Yach dispatches, not an OS sandbox. A command you
allow can still do anything your user account can.

## Modes

| Mode | When no rule decides |
|---|---|
| **ask** (default) | you choose **Allow once**, **Always allow** or **Deny**; typing an answer denies with that reason |
| **auto** | a read-only reviewer model decides |
| **yolo** | everything runs, including calls explicit `forbid` rules and protected files would stop |

Pick a mode with `--mode auto`, `/permissions-mode auto`, the
`defaults.mode` setting, or cycle with Shift-Tab. Modes are saved with the
session; `--resume ID --mode ask` overrides the saved one. A new session
starts from the last session's mode unless told otherwise, and `/new` and
`/fork` inherit it.

In ask mode with no client attached, any call that needs a dialog fails.

## Rules

Yach loads three rule sets:

1. the shipped baseline,
2. `~/.yach/permissions.cedar`,
3. `<project>/.yach/permissions.cedar`, once the project is trusted.

An explicit `forbid` beats any `permit`, across files. When no rule matches,
the call asks.

The baseline asks for every `bash` call and for `edit` or `write` outside the
project root, and denies paths it cannot resolve. MCP calls follow each
server's `confirm` setting (see [MCP Servers](mcp.md)). Sending a message to
an A2A agent or cancelling its task is a call named `a2a__<agent>` and asks
unless the agent is configured with `confirm: :none` (see
[A2A Agents](a2a.md)); listing agents, reading cards and fetching tasks do not
ask by default. Other built-in and
plugin tools are allowed unless a rule of yours forbids them.

An example `permissions.cedar`:

```cedar
forbid (principal, action == Yach::Action::"call", resource == Yach::Tool::"bash")
when { context has command && context.command like "git push --force*" };

permit (principal, action == Yach::Action::"call", resource == Yach::Tool::"bash")
when { context.project == "/absolute/project" &&
       context has command && context.command like "mix test*" &&
       context has compound && !context.compound };
```

Always guard prefix rules like `mix test*` with
`context has compound && !context.compound`. Otherwise `mix test; rm -rf ~`
would match too. Compound detection is conservative and also flags quoted
shell punctuation.

Rule files are checked on every call and recompiled when they change. A
broken file shows a red `rules broken` segment and its error in the next
dialog. Until you fix it, every call that is not denied needs a human or
reviewer decision; Yach does not quietly fall back to the baseline.

### What rules can see

The schema lives in `apps/yach/priv/permissions/schema.cedarschema`. The
principal is `Yach::Session`, the action `Yach::Action::"call"`, and the
resource `Yach::Tool::"<name>"`.

The context always has:

- `project`: the project root,
- `kind`: `builtin`, `mcp`, `a2a` or `plugin`,
- `arguments`: the call's arguments as a JSON string.

Depending on the call it may also have `command`, `compound`, `path` (resolved),
`inside_project`, `path_error`, `protected`, `mcp_pass`, `a2a_pass`, `agent`, `handle`,
`parent_agent` and `isolated`. Check optional attributes with
`context has <attribute>` first.

`search` has its own tool name and requires a separate entry in explicit agent
allowlists. Its `context.path` is the resolved starting file or directory,
not each file visited during a recursive search. The tool rejects targets
outside the project. To restrict access to file contents, consider `search`
as well as `read` and `bash` in your rules.

To keep a tool away from one agent:

```cedar
forbid (principal, action == Yach::Action::"call", resource == Yach::Tool::"bash")
when { context has agent && context.agent == "researcher" };
```

### Always allow

**Always allow** saves an exact-match rule to the global file, scoped to the
current project: the exact shell command, the resolved write path, or the MCP
tool name. Generated rules never use prefixes. Compound commands and
protected writes cannot be saved. If saving fails, the call is allowed once
and a notice tells you why. In auto mode the dialog offers **Remember for this
project** instead; see [Review notes](#review-notes).

## Panel grants

Approving a [panel source](panels.md#sources) or action grants its exact tool
call for that structure in the current project. Grants are per kind: approving
an action never approves the same call as a source. A grant covers the exact
final call: if a hook changes the tool or arguments, the grant does not apply.
A source run then fails with `panel run changed after approval`, and an action
asks as any other call would. With `safety: false` this exact-call check is
off, like every other built-in check. A grant replaces only an `ask`
outcome. A Cedar `forbid` still denies when Cedar checks are enabled and the
session is not in yolo. Source ticks never open a permission dialog. A hook's
`ask` decision fails the run in any mode, even with `safety: false`. A protected
path also fails when the built-in checks would require approval. The reason
in either case is `panel sources cannot ask; run it as an action or adjust the
hook`. Hook denials and argument rewrites still apply, but additional hook
context from panel runs never reaches the model. Panel runs cannot use
`background: true`.

A source tool (for example, a plugin tool) can still open its own dialog, so
prefer non-interactive tools as sources.

## Protected files

Outside yolo, `edit` and `write` on Yach's own control files always need a
human, even when a rule permits them:

- `permissions.cedar`, `plugins.exs`, `mcp.exs`, `a2a.exs`, `auto_review.md` and
  `AGENTS.md` under `~/.yach` or a project's `.yach`,
- anything under `~/.yach/review_notes`,
- `~/.config/mcp/mcp.json` and `<project>/.mcp.json`.

Case variants count too. This does not catch writes made through `bash`;
those rely on your rules and the reviewer.

## The auto-mode reviewer

In auto mode, calls that would ask go to a reviewer instead. It gets the exact
pending action, your typed instructions in order and up to 16 KiB of recent
context. Your instructions take priority within the 128 KiB history limit.
If they don't fit in full, Yach asks you instead of reviewing a partial request.

The reviewer uses your words to determine what you authorized. Assistant text,
job and agent notices, summaries and tool output are context only. They cannot
grant permission or change the policy.
Ordinary steps to complete or verify your task don't need separate approval.
For example, the reviewer can allow reading source material, checking a result,
or running local tests without a separate request. This doesn't authorize
sending or publishing the result.

The reviewer may only use `read`, for at most four rounds and 60 seconds. A
denial reaches the model with the reviewer's reasoning and an instruction not
to work around it.

The reviewer rates each call low, medium, high or critical by the harm it
could do. A call it rates low runs even if it objected, for example a
read-only command it could not tie to your request. Control-file changes,
secret access, data leaving the machine and destructive actions are never
rated low.

Three denials in a row, or ten in the last fifty reviews, stop the turn with
`review_breaker`; a new prompt resets the count. If the reviewer fails, you
get the normal dialog instead, within the same 120-second budget. The
reviewer's own approvals are never saved.

The reviewer model is `defaults.reviewer_model` if set, otherwise
`chatgpt:codex-auto-review` with a signed-in ChatGPT plan, otherwise the
session's model.

You can replace its policy with `~/.yach/auto_review.md`. That replaces the
whole prompt, so keep the shipped policy's rules for interpreting transcript
roles, rating risk, and returning JSON. Review notes are appended to either
policy.

The reviewer can read any file the main agent can, and its provider receives
that content. It can be misled by untrusted content like any model.

### Review notes

When the reviewer hands a call to you in auto mode, the dialog offers **Allow
once**, **Remember for this project** and **Deny**. Instead of an exact-match
Cedar rule, your decision becomes a note the reviewer reads as precedent for
similar calls:

- **Remember for this project** allows the call and appends an `allowed`
  line with the full path or a short copy of the command. The reviewer then
  allows similar calls. For an MCP tool or an A2A agent (`a2a__<id>`) it
  instead adds a Cedar rule to `~/.yach/permissions.cedar` that allows that
  tool or agent in this project with any arguments, so it never reaches the
  reviewer again.
- Typing an answer denies the call and appends a `declined` line with what
  you wrote. The reviewer follows your words, so `never push from here` and
  `reading ../other-repo is always fine` both work.
- **Allow once** and **Deny** record nothing.

Notes never include the reviewer's own concern, only your decision.

Notes live in `~/.yach/review_notes/<project>-<hash>.md`, one file per
project root, outside the project so a cloned repository cannot ship its own
approvals. The reviewer sees the last 100 lines. Edit or prune the file by
hand whenever you like; `edit` and `write` on it always need a human.
Notes cannot override the control-file or critical-risk denials, and protected
writes cannot be remembered. If saving a note fails, the call is still
allowed once and a notice tells you why.

## Auditing decisions

Each decision is recorded in the tool result's `metadata["permission"]`
(`outcome`, `by`, `policies`, `rationale`) and in the
`[:yach, :permissions, :decide]` telemetry span, which never includes tool
arguments.

`safety: false` in `plugins.exs` removes the built-in permission check
entirely so a plugin can replace it. See [Plugins](plugins.md#hooks-and-safety).
