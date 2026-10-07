# Yach

Yach is a headless, supervised session runtime for AI-assisted development. Its north star is resilient, resumable sessions with isolated tools and clients that subscribe to events instead of owning the runtime.

## Tests

```sh
mix test
ANTHROPIC_API_KEY=... OPENAI_API_KEY=... mix test --only integration
```

Live integration tests are skipped for providers without a configured key. They call paid provider APIs; the default suite uses Mimic and needs no network.

## TUI walkthrough

Export `ANTHROPIC_API_KEY` or `OPENAI_API_KEY`, then run from the repository root:

```sh
mix yach
```

A new session reuses the model of the most recently used session; the first run falls back to `YACH_MODEL`, then to the first model available for your keys. `--model openai:gpt-4o-mini` overrides that, `--cwd dir` points a new session at another project and `--resume SESSION_ID` reopens a saved one with the model it last used. While the TUI runs, logs go to `~/.yach/logs/tui.log`.

- **Prompt:** type and press Enter. Shift-Enter or Alt-Enter inserts a newline; pasting multi-line text works. Try `add a @doc to Yach.Session.status/1` and watch the `read` and `edit` calls appear, then check `git diff`.
- **Follow-ups:** prompts sent while a turn runs are queued above the input and start in order when it finishes.
- **Focus:** Tab moves from the input to the transcript (Up/Down/PageUp/PageDown select, Enter expands a tool call or reasoning block), then to the queue when it is not empty (Delete or Backspace removes the selected prompt), then back to the input. Esc returns to the input.
- **Cancel:** Esc in the input cancels the running turn; queued prompts are kept.
- **Commands:** `/models` picks a model for the current session from the providers you have keys for (type to filter, Enter to select; it is persisted with the session), `/new` starts a fresh session with the same model and directory, `/resume` picks a saved session, `/fork` picks an earlier message and opens a new branch from it, `/skill` lists the skills found in the project and your home, `/skill <name>` arms one so the next prompt carries its instructions, `/quit` (or Ctrl-C) restores the terminal and exits.
- **Skills:** folders with a `SKILL.md` (frontmatter `name` and `description`, then markdown) under `<project>/.yach/skills`, `<project>/.agents/skills`, `~/.yach/skills` or `~/.agents/skills`, in that precedence. Every request lists them in the system prompt; the model loads one by reading its `SKILL.md`, and the transcript shows `skill loaded: <name>` whether the model or `/skill` loaded it.

To check recovery, start the TUI under a node name with `elixir --sname yach -S mix yach --model ...`, then connect a second shell with `iex --sname observer --remsh yach@HOST` (use the host part of `node()` from that shell) and kill the session server:

```elixir
[%{id: id} | _] = Yach.Sessions.list()
Process.exit(Yach.Session.Registry.whereis({:server, id}), :kill)
```

The TUI shows `session recovered` and the next prompt works without restarting. `Yach.Sessions.list/0` returns the most recently updated session first, so this targets the session you are using.
