# MCP Servers

Yach can use tools from any [Model Context Protocol](https://modelcontextprotocol.io)
server, over stdio or HTTP, including servers that need OAuth.

## Configuring servers

Servers are read from two files per scope:

- global: `~/.yach/mcp.exs` and `~/.config/mcp/mcp.json`,
- project: `<project>/.yach/mcp.exs` and `<project>/.mcp.json`, once the
  project is trusted (both can start commands, hence the trust check).

When both files of a scope declare the same id, `mcp.exs` wins.

Server ids are lowercase letters, digits, `_` and `-`, without `__`. Ids
`a2a` and `a2a_` are reserved for [A2A agents](a2a.md).

`mcp.exs` returns a map:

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

`.mcp.json` uses the common `mcpServers` format with stdio and
`"type": "http"` entries. An entry without a `type` that has a `url` and no
`command` is treated as http. A value written exactly as `${NAME}` or
`${NAME:-default}` is read from the environment when the server starts.

A stdio server runs in its scope's directory (the project root, or your home
for global servers). `cwd:` in `mcp.exs` changes that, relative to the same
directory, and a relative command like `./bin/srv` resolves against the
server's working directory.

### Options

| Option | Default | Meaning |
|---|---|---|
| `direct_tools` | `[]` | tools also registered on their own, so the model can call them without searching; they show in `/tools` |
| `confirm` | `:destructive` | `:destructive` asks unless the server marks a tool read-only or non-destructive; `:all` always asks; `:none` never does |
| `lifecycle` | on demand | servers start on first call and stop after `idle_timeout` (10 minutes); `:keep_alive` starts one with the session and keeps it running. In `.mcp.json`, write `"lifecycle": "keep_alive"` |
| `call_timeout` | 60s | per call, capped by the session's tool timeout |
| `start_timeout` | 30s | for the server to start, capped the same way |

## The mcp tool

Rather than flooding the model with every tool of every server, Yach gives it
one `mcp` tool with four actions:

- `search`: find tools by words or a `/regex/`,
- `describe`: get a tool's schema,
- `call`: call a tool with `args`,
- `servers`: list servers.

Tool names are `<server>__<tool>`. Hooks, permission prompts and the
transcript all see that inner name, never `mcp`.

An image a tool returns, such as a browser screenshot, goes to the model as a
picture and shows in the transcript. PNG, JPEG, GIF and WebP up to 5 MB work;
any other image stays a one-line placeholder in the result.

Tool lists are cached in SQLite, so searching works even when no server is
running. After a server's config changes, its old tools stay searchable until
the new list arrives.

## Managing servers

`/mcp` shows each server's scope, status, tool count and warnings. In the
popup, Space turns the selected server on or off, Ctrl-K switches it between
on demand and always on (keep-alive), Ctrl-R reconnects it, Ctrl-F refreshes
its tools and Ctrl-L signs in or out. Both Space and Ctrl-K choices are saved
per scope and survive restarts; Ctrl-K's choice overrides the config's
`lifecycle`.

From the input:

- `/mcp reload` re-reads the global and project config, so servers added to
  `.mcp.json` or `.yach/mcp.exs` while a session runs appear without a
  restart. It also lists config warnings, such as entries it skipped and
  why.
- `/mcp reconnect <id>` restarts a server, drops its cached tools and reads
  them again.
- `/mcp refresh <id>` reads the tools again while the cached ones stay usable.

Stdio servers write their stderr to `~/.yach/logs/mcp.log`, so it never lands
on top of the terminal UI. Connection failures still show in `/mcp`.

## OAuth

HTTP servers that use MCP authorization need no extra config. When a server
answers 401, its status becomes **needs sign-in** and calls fail with
`sign-in required, run /mcp login <id>`. Yach never opens a browser on its
own.

`/mcp login <id>` opens the authorization page and prints its URL. Yach
registers itself with the server (dynamic client registration), uses PKCE,
and waits up to 10 minutes for the redirect. Over SSH, open the URL anywhere
and paste the final address with `/mcp login <id> <url>`.

Tokens go to the OS keychain, one per server URL, so every declaration of the
same URL shares the sign-in. They refresh on their own, and a token rejected
mid-call is refreshed and the call retried once. If a refresh is refused, or
the server asks for more scope, the server goes back to needs sign-in.

`/mcp logout <id>` deletes the sign-in and restarts the servers that use that
URL.

For servers without dynamic registration, set a client yourself and register
`http://127.0.0.1/auth/callback` (any port) as its redirect URI:

```elixir
# mcp.exs
transport: {:http, url: "...", oauth: [client_id: "...", client_secret: {:env, "MY_SECRET"}]}
```

```json
// .mcp.json
"oauth": {"clientId": "...", "clientSecret": "${MY_SECRET}"}
```

A server declared with its own `authorization` header never uses OAuth.
Without a usable keychain (for example Linux without a Secret Service),
sign-in fails with the keychain's error.
