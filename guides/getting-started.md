# Getting Started

This guide gets Yach running from a checkout, opens your first session and
shows what happens when a session crashes.

## Requirements

- Elixir 1.20 and a matching Erlang/OTP.
- An Anthropic or OpenAI API key, or a ChatGPT or Claude Pro/Max subscription.
- A terminal. Kitty, Sixel or iTerm2 graphics support is optional and only
  used to show images.

## Run from the checkout

```sh
git clone https://github.com/edlontech/yach.git
cd yach
mix deps.get
export ANTHROPIC_API_KEY=...   # or OPENAI_API_KEY
mix yach
```

No key? Start anyway and run `/login` to sign in with a subscription or to
store an API key in the OS keychain. See [Models and Sign-in](models-and-sign-in.md).

Yach opens a session in the current directory. Type a prompt and press Enter.
Something small is a good first test:

```text
add a @doc to Yach.Session.status/1
```

You will see the `read` and `edit` tool calls in the transcript, and the diff
panel on the right shows the change. By default Yach asks before running shell
commands or writing outside the project; see [Permissions](permissions.md).

## Searching and reading files

With ripgrep (`rg`) on your `PATH`, Yach can use `search` without a shell.
It searches a project file or directory for a regular expression and groups
numbered results by file. For example, these arguments find up to 20 matching
lines across Elixir files, with one line of context on each side:

```json
{"pattern":"defmodule", "path":"apps", "include":"*.ex", "context":1, "limit":20}
```

The default path is the project root. Directory searches respect ignore files,
skip hidden entries and do not follow symlinks. `include` is a filename glob
for directory searches only. The default limit is 100 matching lines. Context
(0 to 10 lines) is marked with `-` instead of `:` and does not count as a match.

`read` can show several sections of one text file in a single call:

```json
{"path":"mix.exs", "ranges":[{"start":1,"end":5},{"start":10,"end":15}], "line_numbers":true}
```

Ranges are inclusive, start at 1 and must be ordered without overlap. Use them
instead of `offset` and `limit`. Both forms support optional `line_numbers`.
All sections share one output budget.

## Install it on your PATH

Build a single binary once and copy it onto your `PATH`, so `yach` works from
any directory without the checkout, Mix or Erlang:

```sh
MIX_ENV=prod mix release yach --overwrite
install burrito_out/yach_* ~/.local/bin/yach
```

The build needs [Zig](https://ziglang.org/) 0.16.0 and `xz` on your `PATH`
([Burrito](https://hexdocs.pm/burrito) packs the release with them). It targets
the machine that builds it (`yach_darwin_aarch64`, `yach_linux_x86_64`, ...)
and bundles that machine's Erlang, so build on each platform you use.

The first run unpacks the bundled release into a per-user directory; `yach
maintenance directory` prints it and `yach maintenance uninstall` removes it.
Run the same two commands to upgrade: every build has its own version, so the
new binary unpacks itself again and deletes the older copy. Commands and MCP
servers started by Yach inherit your own toolchain paths, not the bundled
Erlang.

The binary and `mix yach` share everything under `~/.yach`: sessions,
settings, skills and plugins. The binary builds the plugins you declare by
itself; see [Plugins](plugins.md).

## Starting options

```sh
yach                                  # new session in the current directory
yach --model openai:gpt-4o-mini       # pick the model
yach --cwd ~/code/other-project       # start somewhere else
yach --mode auto                      # permission mode: ask, auto or yolo
yach --continue                       # reopen the latest session of this directory
yach --resume SESSION_ID              # reopen any saved session
```

Without `--model` or `--mode`, a new session takes the `defaults.*`
[settings](configuration.md) if you set them, otherwise whatever your last
session used. The very first run picks the first model your keys can reach,
in ask mode. A resumed session keeps the model it last used.

Logs go to `~/.yach/logs/tui.log` while the client runs.

## Where things live

Everything Yach keeps is under `~/.yach`: the SQLite database with sessions
and usage, settings, permissions, sign-in tokens, logs, plugin builds, and
your global skills and agents. Per-project configuration goes in
`<project>/.yach/`, and Yach reads it only after you trust the project.
[Configuration](configuration.md) lists every file.

## Watch a session recover

Sessions are supervised processes. When one crashes, it restarts with its
history and the client reattaches. You can try it.

Start the client under a node name:

```sh
elixir --sname yach -S mix yach
```

From a second shell, connect and kill the session server. Use the host part
of `node()` from that shell:

```sh
iex --sname observer --remsh yach@HOST
```

```elixir
[%{id: id} | _] = Yach.Sessions.list()
Process.exit(Yach.Session.Registry.whereis({:server, id}), :kill)
```

`Yach.Sessions.list/0` returns the most recently updated session first, so
this hits the one you are using. The client shows `session recovered` and
your next prompt works as usual. Queued prompts and finished background
results that had not reached the model yet are saved as they arrive, so the
restarted session still delivers them. Resuming a stopped session behaves the
same way.

## Next steps

- [Using the TUI](using-the-tui.md) for keys, commands and vim mode.
- [Configuration](configuration.md) for settings, `AGENTS.md` and skills.
- [Agents](agents.md) to delegate work to other sessions.
- [MCP Servers](mcp.md) and [Plugins](plugins.md) to add tools.
