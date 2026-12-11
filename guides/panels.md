# Panels

Panels are small status boards shown above the input while the model works. Think of a test board showing the suite status, the failure count and
a progress bar, updated as the model fixes things.

The model only defines or activates a panel when you ask for one. Once a
panel is active, the model keeps it current as it works.

Panels belong to the team: the root and all its agents read and update the
same boards, and the root's client shows them.

## Structures

A structure is the reusable shape of a panel:

- a name (`[a-z][a-z0-9_-]{0,31}`),
- a title,
- an instruction telling the model what to keep in it,
- 1 to 12 typed fields.

| Field type | Value |
|---|---|
| `text` | up to 200 characters |
| `number` | a number, with an optional `unit` such as `%` |
| `status` | `ok`, `warn`, `fail` or `pending`, coloured |
| `progress` | `{"current": n, "total": m}`, drawn as a bar |
| `list` | up to 20 strings |
| `gauge` | a percentage from 0 to 100 |
| `sparkline` | up to 60 non-negative integers, oldest first |
| `bar_chart` | up to 10 `{"label": s, "value": n}` bars |
| `table` | 1 to 6 declared `columns`, up to 10 rows of single-line strings |

Structures are stored per scope. `global` ones are available everywhere;
`project` ones only in that project, once it is trusted. A project structure
hides a global one with the same name.

Plugins can bring structures too, named `<plugin>/<name>` and listed with
the scope `plugin` while the plugin runs. Each one says who may set its
values: the plugin, the model or both. The model can activate any of them,
but `set` fails on panels only their plugin writes, and those are left out
of its system prompt. When a plugin stops, its panels are hidden; they come
back with their values when it is ready again. See
[Writing Plugins](writing-plugins.md#panels).

## The panel tool

The model manages panels with the `panel` tool:

| Action | What it does |
|---|---|
| `define` | store a structure (name, title, instruction, fields, optional `source` and `actions`, `scope` defaulting to `project`) |
| `activate` | turn a structure into a panel in this session |
| `set` | update values (`null` clears a field); replies with every current value |
| `deactivate` | remove the panel |
| `list` | show active panels and available structures |

A panel keeps a snapshot of its structure. To pick up a redefinition,
deactivate the panel and activate it again. A redefinition can still revoke
approval for an active source.

Active panels and their values are saved with the session and come back on
`/resume` and after a crash. `/new` and `/fork` start without panels.

The system prompt describes each active panel (title, instruction, fields) but
never its values, so updates don't invalidate the prompt cache. The model
reads values from `set` replies or `list`.

## Sources

Add `source` to a structure's `define` call to refresh its fields from a tool
instead of using `set`. Set `tool` to the tool name, `arguments` to a JSON
object (default `{}`), and `interval` to a whole number of seconds from 5 to
3600 (default 30). `codemode`, `agents`, `panel`, `ask_user_question`, `todo`
and `compact` cannot be sources or actions. Name an MCP tool directly as
`<server>__<tool>`, or through the `mcp` proxy with `call` and `args`. Plugin
structures do not use sources.

The tool must return a JSON object keyed by field name, such as
`{"suite":"ok","failures":0}`. Omitted fields keep their values and `null`
clears a field. If any field is invalid, none of the values change.

Outside yolo, activating a source without a grant opens an **Approve** or
**Deny** dialog showing the exact tool and arguments. The title shows
`awaiting approval` while the dialog is open, and `not approved` if you deny
or no client is attached. Approving saves a grant for this project, structure
name, and exact tool and arguments, even for a global structure. Changing only
the interval does not change the grant. Source and action grants are separate:
approving an action never lets the same call run as a source. If a hook
changes the call before it runs, the grant no longer applies, so the source
run fails and the action asks again.

Resume and restart never ask for source approval. Outside yolo, only granted
sources resume polling. Reactivate a `not approved` panel to ask again.
Redefining the structure with a different call or deleting it drops the old
grant. Outside yolo, an active source with a dropped grant stops at the next
tick and shows `not approved`. Deactivate and activate again to use a new
definition.
Revoking project trust stops a project panel's source at the next tick unless
a global structure with the same name defines the same tool and arguments.
In yolo, a source can run without a grant. If it is polling when you leave
yolo without a grant, it stops at the next tick and shows `not approved`.

A source runs as soon as it can, then waits the interval after each run.
Runs never overlap and time out at the shorter of the interval and the tool
timeout. A run error keeps the last values and shows `error: <reason>` in
red in the title. The next successful run clears the error. Source runs do
not appear in the session transcript. See
[Panel grants](permissions.md#panel-grants) for permission and hook rules.

## Actions

Add `actions` to a structure's `define` call to give the operator tool calls
they can run on demand. A structure can have up to six actions. Each has a
unique `name` matching `[a-z][a-z0-9_-]{0,31}`, a `label` of up to 40
characters, a `tool` name, and a JSON object of `arguments` (default `{}`).
Plugin structures do not use actions.

Open an active panel from `/panels`, select an action below the fields, and
press **Enter** to run it. Outside yolo, the first run without a grant asks
for approval and shows the exact tool and arguments. If either changes,
deactivate and reactivate the panel, then approve the new call. A grant
never overrides a Cedar denial. If a hook asks or a protected-path check
requires approval, the action can still prompt you. Actions cannot run in
the background. See [Panel grants](permissions.md#panel-grants).

A successful action can return a JSON object keyed by field name to update
the panel, marked `updated by action`. Other successful output leaves field
values alone. A nonzero `bash` exit counts as a failure (`error: exit N`).
After the action, an approved source is asked to refresh; the request is
skipped while a source run is already in flight. The action and its output
are not sent to the model.

Action failures show in three places: an immediate rejection (for example,
`action already running`) is a status-line notice, a run error shows in the
panel title, and while the source awaits approval or is not approved, a run
error is a notice in the transcript instead.

## In the client

Each panel is a bordered block above the input, titled with the panel's title
and who last wrote to it. Approval statuses are dimmed. Simple fields share
the first row, for example
`suite ok · failures 0 · progress ▰▰▰▱ 12/16`. Gauges, sparklines, bar charts
and tables get rows of their own. Panels take at most half the screen, and
rows that don't fit are cut from the bottom.

`/panels` opens a picker: active panels first (Enter opens the full panel,
Ctrl-X deactivates it), then the available structures with their scope (Enter
activates one).

To delete an agent-generated structure, select its saved row under **available
structures**, press **Delete**, then confirm with **Y**. This removes only the
selected project or global definition. Active panels keep their structure and
values; use **Ctrl-X** on an active panel to deactivate it. Plugin structures
cannot be deleted here.

Panels show on the root view only. When you view an agent, you see that
agent's own widgets instead.
