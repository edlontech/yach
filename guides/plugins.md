# Plugins

Plugins add tools, slash commands, hooks, listeners, skills and agents to
Yach. They are ordinary Mix projects written in Elixir. Each one runs on its
own BEAM node, so a broken plugin cannot crash your session.

This guide covers installing and managing plugins. To build one, see
[Writing Plugins](writing-plugins.md).

Plugins are trusted code. A plugin runs with your user's permissions and its
node is connected to Yach's, so it can do anything Yach can. The separate
node protects you from crashes and dependency conflicts, not from a
malicious plugin. Install only plugins you trust.

## Adding and removing plugins

One command builds a plugin and declares it:

```sh
yach plugins add my_plugin "~> 1.0"                              # from Hex
yach plugins add team_tools --github acme/team_tools --tag v0.3.0
yach plugins add local_plugin --path ../local_plugin
yach plugins remove my_plugin
```

The name is the plugin's OTP application name. `--git URL` works like
`--github`, and `--tag`, `--branch` or `--ref` pick the revision. The plugin
is written to `plugins.exs` only when its build works, so a typo never
leaves a broken declaration behind. Adding a plugin that is already declared
replaces its entry. From a checkout, the same commands are
`mix yach plugins ...`.

By default the plugin is added for every session. With `--project` it is
added for the project in the current directory (or `--cwd DIR`) only. In a
session that is already open, run `/plugins reload` to pick up the change.

## The `plugins.exs` file

The commands above keep `plugins.exs` for you, and you can also edit it by
hand. There are two:

- `~/.yach/plugins.exs` for every session.
- `<project>/.yach/plugins.exs` for one project, read only after you trust it.

The file holds a map. Each entry in `plugins` is a normal Mix dependency, so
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

The file is data, not code: Yach parses it and never runs it, so function
calls such as `System.get_env/1` are refused. Comments are lost when
`yach plugins add` or `remove` rewrites it. Declaring a plugin still means
running that plugin's code, which is why the project file waits for trust
and why Yach asks before the model edits it (see
[Permissions](permissions.md)).

## Installing

Declaring a plugin by hand is enough too. When a session starts, or after
`/plugins reload`, Yach builds every declared plugin that is not installed
yet in the background and starts it when the build is done. `/plugins` shows
it as `installing` meanwhile, and a prompt you send during the build waits
for it (up to 5 minutes) instead of failing. If the build fails, the plugin
goes back to `needs_install` with the reason, and the next session or
`/plugins reload` tries again.

A build downloads and compiles the plugin and its dependencies, which runs
their code. For a project's `plugins.exs` this only happens once you trust
the project.

You can also build ahead of time from the command line, which shows the full
build output:

```sh
yach plugins install          # build every declared plugin not yet installed
yach plugins update my_plugin # rebuild one against fresh dependencies
yach plugins list             # show each plugin's scope and status
```

From a checkout, the same commands are `mix yach plugins ...`.

All three accept `--cwd DIR` to work on another project. When that project has
a `.yach/plugins.exs` and is not trusted yet, the command asks before
reading it. If you decline, only global plugins are used.

A build runs `deps.get` and `compile` in a private Mix project, boots the
result once to read its manifest, and stores the artifact under
`~/.yach/plugins/artifacts/`. Identical inputs reuse the same artifact. Build
errors name the stage that failed, such as `my_plugin: failed at compile: ...`.
An artifact that no installation has used for a week is deleted by a later
`install` or `update`.

The release carries its own Erlang, Elixir and Mix for these builds, so you
do not need Elixir installed. The first build downloads Hex and rebar3 into
`~/.yach/mix`.

## Managing plugins in a session

- `/plugins` lists the plugins the session can see as `id (scope): status`.
- `/plugins restart <id>` restarts one plugin's node.
- `/plugins reload` re-reads `plugins.exs` and the installed builds, and
  builds what is missing.

A status is one of:

| Status | Meaning |
|---|---|
| `ready` | running, its tools and hooks are active |
| `pending`, `booting` | starting up |
| `installing` | being built in the background |
| `needs_install` | not built yet, its declaration changed, or its last build failed (the reason follows); Yach builds it at the next session start or `/plugins reload` |
| `failed` | failed 3 times in a row to boot or to stay up for 10 seconds, or its names clash; the reason follows |
| `unavailable` | its node stopped |

## Scopes and precedence

Global plugins load in every session. Project plugins load on top once the
project is trusted. When both declare the same id, the project one wins and
the global one is hidden in that project.

Plugin names must not clash. A plugin whose tool or command names are already
taken by a built-in, an MCP tool or another visible plugin does not start.
A running plugin keeps its names; among plugins that start together, the one
declared first does.

Upgrading Yach keeps your installed plugins. Only a release that changes the
plugin protocol makes them `failed` with a reason that asks for
`yach plugins update <id>`.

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
without the check. A declared plugin that is not installed blocks them too,
since Yach cannot know yet whether it has hooks: while it is `installing`
your prompt waits, and after a failed build it stays blocked until you fix
or remove the declaration. Commands and `/plugins` keep
working, so you can always restart or fix things from the session. An
installed plugin without hooks never blocks a session; its tools are simply
missing until it is ready.
