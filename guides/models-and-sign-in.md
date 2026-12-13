# Models and Sign-in

Yach talks to Anthropic and OpenAI models, either with API keys or through a
ChatGPT or Claude Pro/Max subscription. Model specs look like
`provider:model`, for example `openai:gpt-4o-mini`. `/models` lists the ones
you can reach.

## API keys

Export `ANTHROPIC_API_KEY` or `OPENAI_API_KEY` before starting Yach, or run
`/login`, pick the provider and paste the key. Keys entered through `/login`
are stored in the OS keychain and take precedence over the environment
variable.

## Subscriptions

`/login` also lists the ChatGPT and Claude Pro/Max plans. Picking one opens
the provider's sign-in page in your browser and waits up to 10 minutes for the
redirect back to Yach.

Over SSH, open the printed URL on any machine, finish signing in, and paste
the address the browser ended on with `/login <url>`.

Tokens are stored owner-only in `~/.yach/auth/` and refresh on their own. If
a refresh is refused, you are signed out and the next request asks you to
`/login` again. `/logout` lists what you are signed in to.

After signing in, a session whose model has no credentials moves to the
plan's first model.

### Claude Pro/Max

Claude plan models appear in `/models` as `claude:<model>`, labelled
`(Claude plan)`, next to any `anthropic:` models from an API key.

Anthropic bills a request to the plan only when it looks like it came from
Claude Code, so Yach sends these requests the same way: Claude Code's headers
and user agent, and a system prompt that starts with the Claude Code identity.
On this route Yach drops its own name from the default prompt.

Anthropic also requires a recent enough Claude Code version for newer models.
Yach bundles one, and if Anthropic rejects a request as
`claude_code_version_too_old`, it retries once with the version named in the
error and keeps using it until the VM stops. To pin a version instead:

```sh
export YACH_CLAUDE_CODE_VERSION=2.1.323
```

Use a bare `X.Y.Z` (check with `npm view @anthropic-ai/claude-code dist-tags`).
A pinned version is never raised, so if it is too old the error tells you
which version to set.

### ChatGPT

ChatGPT plan models appear as `chatgpt:<model>`. A signed-in ChatGPT plan is
also the default for the auto-mode reviewer (see [Permissions](permissions.md)).

The account's model list is fetched at start and cached for ten minutes; an
older list is shown at once and updated in the background. Signing in or out
drops it. Run `/models refresh` to fetch it again before opening the picker.

## Retries

Rate limits, server errors, timeouts and dropped connections are retried
`model.retries` times (3 by default), waiting 2, 4 and 8 seconds, or whatever
the provider's `retry-after` says. Each retry shows the error in red. Set it
to 0 to fail the turn at once.

A response stream counts as dropped after 10 minutes without data. Streams
can go quiet for minutes while the model writes a large tool argument, such
as a whole file.

## Prompt cache

Each session sends a stable cache key, so consecutive turns read the
provider's prompt cache instead of paying for the whole prompt again. The
status line shows `cache warm` after each response and `cache cold` once the
cache has likely expired (5 minutes after the last request, or the configured
retention). It is an estimate; the provider decides when to evict.

### Keepalive

Coming back after a coffee break to a cold cache is expensive, so an idle
session keeps the cache warm for a while. After a completed turn, it sends a
small keepalive request every `prompt_cache.keepalive_interval` (4m30s) until
`prompt_cache.keepalive_window` (15m) has passed: by default at 4.5, 9 and
13.5 minutes.

A ping replays the session's exact prompt plus one short message that is
never saved or shown, and is cancelled as soon as the provider starts
answering. Each ping costs a cache read of the prompt, a small cache write
and whatever output was produced before the cancel, which on reasoning models
can include hidden reasoning tokens.

A new prompt, compaction or job notice cancels a pending ping, and a failed
ping stops keepalive until the next turn. Agents are never pinged. Pings run
`before_model_request` hooks, count against plan limits, and are not recorded
in `/usage`. Set `prompt_cache.keepalive_window` to `0s` to turn them off.

### Retention

`prompt_cache.retention.anthropic` and `prompt_cache.retention.openai` (unset
by default) ask the provider to keep the cache longer:

- Anthropic: `5m`, `1h`, or `none` to turn caching off. `1h` cache writes cost
  2x the input price instead of 1.25x. `claude:` models use this value too.
- OpenAI: `in-memory` or `24h`. Models that do not support the value fail
  their requests.

`chatgpt:` models ignore retention. Setting a retention for a provider turns
keepalive pings off for it, and sessions with retention `none` show no cache
indicator.
