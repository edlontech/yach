# Yach

Yach is a coding agent built on Elixir and OTP.

Ermagherd! Another one? Why?

Well, i want to :D

> Yach is in active development. Expect rough edges and breaking changes.

## Quick start

You need Elixir 1.20.

```sh
git clone https://github.com/edlontech/yach.git
cd yach
mix deps.get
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
