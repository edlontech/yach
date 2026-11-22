# Panels

Panels are small status boards the model keeps above the input while it
works. Think of a test board showing the suite status, the failure count and
a progress bar, updated as the model fixes things.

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
| `define` | store a structure (name, title, instruction, fields, `scope` defaulting to `project`) |
| `activate` | turn a structure into a panel in this session |
| `set` | update values (`null` clears a field); replies with every current value |
| `deactivate` | remove the panel |
| `list` | show active panels and available structures |

A panel keeps a snapshot of its structure, so redefining a structure changes
nothing until the panel is activated again.

Active panels and their values are saved with the session and come back on
`/resume` and after a crash. `/new` and `/fork` start without panels.

The system prompt describes each active panel (title, instruction, fields) but
never its values, so updates don't invalidate the prompt cache. The model
reads values from `set` replies or `list`.

## In the client

Each panel is a bordered block above the input, titled with the panel's title
and who last wrote to it. Simple fields share the first row, for example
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
