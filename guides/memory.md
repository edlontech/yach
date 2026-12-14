# Memory

Memory keeps small facts about a project across sessions: preferences ("short
one-line commit messages"), decisions ("tests use Mimic, never real HTTP") and
specific details ("the staging deploy needs `--no-cache`"). It is for facts
that do not belong in `AGENTS.md`.

## How it works

Each memory is one Markdown file with YAML frontmatter:

```markdown
---
name: commit-style
description: "One-line commit messages, no body unless needed"
type: preference
---

The user prefers concise history; add a body only for non-obvious changes.
```

- `name`: a lowercase slug (`a-z`, `0-9`, `-`), also the file name.
- `description`: one line, shown in the index.
- `type`: `preference`, `decision` or `detail`.

At startup, each session saves an index of memory names, types and descriptions
in the session database. The system prompt uses that same index even after a
restart, so memory changes do not invalidate the cached conversation. The
index does not include memory bodies.

The model saves memories on its own when you state a preference, make a
decision or it learns a detail worth keeping, and whenever you ask it to
remember something. Saving an existing name replaces that memory.

## Where memories live

Memories are stored per project, outside the repository:

```
~/.yach/memory/<project-basename>-<hash>/<name>.md
```

The hash comes from the project's full path, which is the directory the
session started in. Starting Yach from a subdirectory gives that
subdirectory its own memories. Because the folder lives outside the
repository, memories stay private and a cloned repository cannot plant any.

You can edit or delete the files by hand. Reads by name always use the current
files. New sessions and newly spawned agents see the latest index. Existing
sessions can still list old descriptions or deleted names, and can read new
memories if you give them the name. Files without a `name` and `description`
are skipped.

## The `memory` tool

| Action | Arguments |
|---|---|
| `save` | `name`, `description`, `type`, `content` |
| `read` | `name` |
| `delete` | `name` |

The tool only touches the current project's memory folder, so it runs
without a permission prompt like the other built-in tools. To turn it off,
forbid it in a `permissions.cedar` file (see [Permissions](permissions.md)).
The index is left out of the prompt when the tool is not available to a
session.
