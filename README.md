# Yach

Yach is a headless, supervised session runtime for AI-assisted development. Its north star is resilient, resumable sessions with isolated tools and clients that subscribe to events instead of owning the runtime.

## Tests

```sh
mix test
ANTHROPIC_API_KEY=... OPENAI_API_KEY=... CONTEXT7_API_KEY=... mix test --only integration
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
- **Permission mode:** Shift-Tab or `/mode` cycles ask (dim), auto (yellow) and yolo (red) in the status line; `/mode auto` sets one directly. Start with `--mode`, or set `YACH_MODE` for fresh sessions. `/new` and `/fork` inherit the mode.
- **Cancel:** Esc in the input cancels the running turn; queued prompts are kept.
- **Questions:** the model's `ask_user_question` calls open one popup per question. Up/Down move, Space toggles an option in a multi-select, Enter answers, the last row lets you type your own answer and Esc cancels the tool call.
- **Reasoning:** model thinking stays in the transcript (also when resuming) as a collapsed block. Ctrl-T or `/thinking` hides or shows all of it; the status line says `thinking hidden` while it is off.
- **Commands:** `/models` picks a model for the current session from the providers you have keys for (type to filter, Enter to select; it is persisted with the session), `/new` starts a fresh session with the same model and directory, `/resume` picks a saved session, `/fork` picks an earlier message and opens a new branch from it, `/skills` (or `/skill`) opens a filterable skill popup (Enter arms the selected skill; Esc closes it), `/skill <name>` arms one so the next prompt carries its instructions, `/thinking` toggles reasoning, `/quit` (or Ctrl-C) restores the terminal and exits.
- **Skills:** folders with a `SKILL.md` (frontmatter `name` and `description`, then markdown) under `<project>/.yach/skills`, `<project>/.agents/skills`, `~/.yach/skills` or `~/.agents/skills`, in that precedence. Every request lists them in the system prompt; the model loads one by reading its `SKILL.md`, and the transcript shows `skill loaded: <name>` whether the model or `/skill` loaded it.
- **AGENTS.md:** `~/.yach/AGENTS.md` and, once the project is trusted, `<project>/AGENTS.md` are re-read on every request and appended to the system prompt, global first.

To check recovery, start the TUI under a node name with `elixir --sname yach -S mix yach --model ...`, then connect a second shell with `iex --sname observer --remsh yach@HOST` (use the host part of `node()` from that shell) and kill the session server:

```elixir
[%{id: id} | _] = Yach.Sessions.list()
Process.exit(Yach.Session.Registry.whereis({:server, id}), :kill)
```

The TUI shows `session recovered` and the next prompt works without restarting. `Yach.Sessions.list/0` returns the most recently updated session first, so this targets the session you are using.

## MCP servers

Yach reads MCP servers from two files per scope: `~/.yach/mcp.exs` and `~/.config/mcp/mcp.json` for every session, plus `<project>/.yach/mcp.exs` and `<project>/.mcp.json` once the project is trusted (both name commands to run, so trust gates reading them). On an id clash `mcp.exs` wins. `.mcp.json` uses the usual `mcpServers` format with stdio and `type: "http"` entries; a value written exactly as `${NAME}` or `${NAME:-default}` is read from the environment when the server starts.

```elixir
%{
  servers: [
    codebase_memory: [
      transport: {:stdio, command: "codebase-memory-mcp", args: ["serve"]},
      direct_tools: ["search_graph"],
      confirm: :none
    ],
    context7: [
      transport: {:http, url: "https://mcp.context7.com/mcp",
                  headers: %{"CONTEXT7_API_KEY" => {:env, "CONTEXT7_API_KEY"}}},
      lifecycle: :keep_alive
    ]
  ]
}
```

- **The `mcp` tool:** the model sees one `mcp` tool for all servers. It takes one action per call: `search` (words or `/regex/`), `describe` (a tool name, returns its schema), `call` (a tool name plus `args`) and `servers`. Tool names are `<server>__<tool>`; hooks, the safety prompt and the transcript see that inner name, never `mcp`.
- **`direct_tools`:** tools listed here are also registered on their own, so the model can call them without searching. They show up in `/tools`.
- **`confirm`:** `:destructive` (default) asks before a tool unless the server marks it read-only or non-destructive; `:all` always asks; `:none` never does.
- **`lifecycle`:** servers start on their first call and stop after `idle_timeout` (default 10 minutes); `:keep_alive` keeps one running. Tool lists are cached in SQLite, so search works with nothing running. Other options: `call_timeout` (60 s), `start_timeout` (30 s), both capped by the session's tool timeout.
- **`/mcp`:** opens a filterable popup showing each server's scope, status, tool count and warnings without adding list output to the transcript (Esc or Enter closes it); `/mcp reconnect <id>` restarts one and re-reads its tools.
