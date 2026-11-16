# Project instructions

## Development status

Yach is in active development. Breaking changes are allowed, and backward compatibility is not a requirement unless explicitly requested for a task.

- Prefer a clean change over compatibility layers, shims, deprecated aliases, fallback paths, or dual implementations.
- When changing a contract, update affected callers and documentation together. Remove superseded code rather than preserving the old behavior.
- This policy does not relax security, permission checks, or safeguards against unintended data loss.

## Project layout

Yach is an Elixir umbrella project targeting Elixir `~> 1.20`. It provides a headless, supervised runtime for AI-assisted development sessions.

- `apps/yach`: core session runtime, tools, permissions, persistence, and MCP integration.
- `apps/yach_sdk`: plugin contracts and runtime support.
- `apps/yach_tui`: terminal client.
- `config`: shared umbrella configuration.

Keep the runtime independent of the terminal client. Clients subscribe to runtime events rather than owning session execution.

## Commands

Run commands from the repository root:

```sh
mix deps.get                 # Install dependencies
mix format                   # Format umbrella source files
mix format --check-formatted # Check formatting
mix test                     # Run the default, non-integration suite
mix docs                     # Build API docs and guides into doc/
mix yach                     # Start the terminal client
```

Prefer targeted tests while iterating, such as `mix test apps/yach/test/path_to_test.exs`.

Integration tests run with `mix test --only integration` and configured provider keys. They can call paid external APIs; do not run them without explicit approval. The default suite uses Mimic and needs no network. Never commit credentials or `.env` contents.

## Working conventions

- Make the smallest complete change. Reuse existing patterns and dependencies before introducing abstractions or new packages.
- Preserve supervision, session recovery, and runtime/client separation when changing execution flows.
- Keep permission and project-trust checks intact. Tool dispatch guards are not an OS sandbox.
- Add focused regression tests for bug fixes and behavior changes. Report which checks ran and which were skipped.
- Update the relevant guide in `guides/` when changing user-facing commands, configuration, or behavior. Keep `README.md` short: an overview, quick start and links to the guides. New guides must be added to `docs/0` in the root `mix.exs`.
- This checkout uses colocated Jujutsu and Git. Prefer `jj` for history changes; do not commit or push unless requested.
