# Yach

Yach is a coding agent built on Elixir and OTP.

Most coding agents tie the session to the terminal it runs in: close the
window or crash the process and the work in flight is gone. In Yach a session
is a supervised process in a headless runtime. The terminal client is just
one subscriber to its events. If a session crashes, it restarts with its
history, queued prompts and pending results, and the client picks up where
it left off.

> Yach is in active development. Expect rough edges and breaking changes.

## What you get

- **Your models, your way.** Anthropic and OpenAI with API keys, or sign in
  with a ChatGPT or Claude Pro/Max plan.
- **Sessions you can come back to.** Resume, continue or fork any session.
  Everything is stored in SQLite under `~/.yach`.
- **Agents.** Spawn sessions that work in parallel, message each other and
  report back, with limits so they cannot run away.
- **Permissions you can read.** Cedar rules, three modes (ask, auto with a
  reviewer model, yolo) and protected config files.
- **Tools that stay out of the way.** MCP servers (with OAuth), background
  jobs, and an optional Elixir scripting tool for chaining calls.
- **Plugins in Elixir.** Tools, slash commands, hooks and listeners, each
  plugin running on its own BEAM node.
- **The usual comforts.** Skills, `AGENTS.md`, a live diff panel, task lists,
  status panels, vim keys, and token and cost history.

## Quick start

You need Elixir 1.20.

```sh
git clone https://github.com/edlontech/yach.git
cd yach
mix deps.get
export ANTHROPIC_API_KEY=...   # or OPENAI_API_KEY, or run /login once inside
mix yach
```

To use `yach` from anywhere, build a single binary (needs Zig 0.16.0 and `xz`)
and install it:

```sh
MIX_ENV=prod mix release yach --overwrite
install burrito_out/yach_* ~/.local/bin/yach
```

Then `cd` into a project and run `yach`. `yach --continue` reopens your last
session there.

## Documentation

The guides live in `guides/` and in the generated docs
(`mix docs`, then open `doc/index.html`).

- [Getting Started](guides/getting-started.md)
- [Using the TUI](guides/using-the-tui.md)
- [Configuration](guides/configuration.md)
- [Models and Sign-in](guides/models-and-sign-in.md)
- [Permissions](guides/permissions.md)
- [Agents](guides/agents.md)
- [Panels](guides/panels.md)
- [Memory](guides/memory.md)
- [Background Jobs](guides/background-jobs.md)
- [Codemode](guides/codemode.md)
- [MCP Servers](guides/mcp.md)
- [A2A Agents](guides/a2a.md)
- [Plugins](guides/plugins.md)
- [Writing Plugins](guides/writing-plugins.md)

## How it fits together

Yach is an umbrella with three apps:

- `apps/yach` is the runtime: sessions, tools, permissions, persistence, MCP
  and plugin hosting.
- `apps/yach_sdk` holds the contracts plugins build against.
- `apps/yach_tui` is the terminal client.

The runtime knows nothing about the terminal. Clients subscribe to session
events and send input back, so another client could drive the same sessions.

## Development

```sh
mix test                        # default suite, no network
mix format --check-formatted
mix docs                        # API docs and guides in doc/
```

Integration tests call real, paid provider APIs and are skipped for providers
without a key:

```sh
ANTHROPIC_API_KEY=... OPENAI_API_KEY=... CONTEXT7_API_KEY=... mix test --only integration
```
