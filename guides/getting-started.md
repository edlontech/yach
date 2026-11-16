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

## Install it on your PATH

Build a release once and link it, so `yach` works from any directory without
the checkout or Mix:

```sh
MIX_ENV=prod mix release yach --path ~/.yach/install --overwrite
ln -sfn ~/.yach/install/bin/yach-tui ~/.local/bin/yach
```

Run the same two commands to upgrade. Commands and MCP servers started by
Yach inherit your own toolchain paths, not the release's bundled Erlang.

The release and `mix yach` share everything under `~/.yach`: sessions,
settings, skills and plugins. Plugins are still installed with
`mix yach.plugins` from the checkout, since the release ships only the client.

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
