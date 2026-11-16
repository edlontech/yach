# Plugins

Plugins add tools, slash commands, hooks, listeners, skills and agents to
Yach. They are ordinary Mix projects written in Elixir. Each one runs on its
own BEAM node, so a broken plugin cannot crash your session.

This guide covers installing and managing plugins. To build one, see
[Writing Plugins](writing-plugins.md).

## Declaring plugins

Plugins are declared in `plugins.exs`, in two places:

- `~/.yach/plugins.exs` for every session.
- `<project>/.yach/plugins.exs` for one project, read only after you trust it.

The file returns a map. Each entry in `plugins` is a normal Mix dependency, so
Hex, git, `github:` and `path:` sources all work as they do in `mix.exs`:

```elixir
%{
  plugins: [
    {:my_plugin, "~> 1.0"},
    {:team_tools, github: "acme/team_tools", tag: "v0.3.0"},
    {:local_plugin, path: "../local_plugin", disable_hooks: ["noisy"]}
  ]
}
```

A relative `path:` is resolved against the directory of the `plugins.exs`
that declares it. Git URLs with credentials in them are refused.

The file is Elixir code that Yach evaluates. That is why the project file waits
for trust, and why Yach asks before editing it (see
[Permissions](permissions.md)).

## Installing

Plugins are built ahead of time, never while a session is waiting:

```sh
mix yach.plugins install          # build every declared plugin not yet installed
mix yach.plugins update my_plugin # rebuild one against fresh dependencies
mix yach.plugins list             # show each plugin's scope and status
```

All three accept `--cwd DIR` to work on another project. When that project has
a `.yach/plugins.exs` and is not trusted yet, the task asks before evaluating
it. If you decline, only global plugins are used.

A build runs `deps.get` and `compile` in a private Mix project, boots the
result once to read its manifest, and stores the artifact under
`~/.yach/plugins/artifacts/`. Identical inputs reuse the same artifact. Build
errors name the stage that failed, such as `my_plugin: failed at compile: ...`.

`mix yach.plugins` needs a Mix checkout. The standalone release ships only the
terminal client, but it uses the same `~/.yach`, so plugins installed from the
checkout work there too.

## Managing plugins in a session

- `/plugins` lists the plugins the session can see as `id (scope): status`.
- `/plugins restart <id>` restarts one plugin's node.
- `/plugins reload` re-reads `plugins.exs` and the installed builds.

A status is one of:

| Status | Meaning |
|---|---|
| `ready` | running, its tools and hooks are active |
| `pending`, `booting` | starting up |
| `needs_install` | not built yet, its declaration changed, or it was built for another Yach version; run `mix yach.plugins install` |
| `failed` | crashed or failed to boot 3 times within 10 seconds; the reason follows |
| `unavailable` | its node stopped |

## Scopes and precedence

Global plugins load in every session. Project plugins load on top once the
project is trusted. When both declare the same id, the project one wins and
the global one is hidden in that project.

Plugin names must not clash. A plugin whose tool or command names are already
taken by a built-in, an MCP tool or another visible plugin does not start.

Plugin skills and agents come after your own: project folders, then home
folders, then plugins.

## Hooks and safety

Hooks are the part of a plugin that can block or change what the model does.
Two settings in `plugins.exs` control them:

- `disable_hooks:` on an entry turns off specific hooks of that plugin by id.
- `safety: false` at the top level removes Yach's built-in permission hook, so
  a plugin can replace it. The project file's setting wins over the global
  one.

```elixir
%{
  safety: false,
  plugins: [{:my_policy, path: "../my_policy"}]
}
```

Hooks fail closed. If a plugin with hooks is not ready, or one of its hooks
crashes or times out, tool calls and model requests fail rather than run
without the check. Commands and `/plugins` keep working, so you can always
restart or fix things from the session. Plugins without hooks never block a
session; their tools are simply missing until they are ready.
