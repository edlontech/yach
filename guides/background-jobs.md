# Background Jobs

Long commands shouldn't block the conversation. Set `"background": true` on a
`bash` or `codemode` call, or on an `a2a` `send` (see [A2A Agents](a2a.md)),
and it runs as a job while the model keeps working.
The call returns a session-local id such as `"j1"`.

The model is told to background anything expected to take more than a minute.
Jobs follow the same hooks, permission rules and trust checks as foreground
calls. They are not sandboxed.

## Timeouts

A job may run for `jobs.timeout` (30 minutes by default). A background
`codemode` script gets that deadline as a whole, but each tool call inside it
is still capped by `tools.timeout` (5 minutes). Nested calls show up as
`<job id>/<n>` and are listed in the finish notice's
`metadata["nested_calls"]`.

## The jobs tool

The model checks on jobs with the `jobs` tool:

| Action | What it does |
|---|---|
| `list` | all jobs in the session |
| `output` | a job's output so far (`id`) |
| `wait` | wait for a job (`id`), returning before the call's own deadline even if it is still running |
| `kill` | stop a job (`id`); for an `a2a` job this also cancels the remote task |

Output is capped like foreground `bash` output.

## When a job finishes

Unless the model already collected it with `wait` or `kill`, a finished job
posts a notice with its output to the session. If a turn is running, the
notice joins the next model request. If the session is idle, the notice starts
a new turn. The client shows only the notice header, and `jobs <n>` in the
status line counts running jobs.

## In the client

`/jobs` lists the viewed session's jobs, newest first, with status, age and
command. Enter opens a job's output (type to filter lines, Esc goes back) and
Ctrl-X kills a running job. Killing a job yourself does not wake the model; it
gets the usual `[job <id> finished: killed]` notice with its next turn.

## Limits

Jobs die with their session. On resume or fork, jobs that were still running
are reported as `[job <id> interrupted: ...]`.

Killing a `bash` job, timing it out or shutting down the session sends SIGTERM
to the shell and its descendants, then SIGKILL to any of them still running a
second later. Processes that detach (`setsid`, `nohup ... &`, double fork) can
survive. A `codemode` job is stopped through the session's task supervisor,
but shells started by its nested foreground `bash` calls are not killed with
it. A VM killed with `kill -9` leaves job processes behind.
