# Codemode

Codemode gives the model a `codemode` tool that runs a small Elixir script.
The script can call other tools, chain their results and filter large output
before any of it reaches the context. It helps when calls depend on each
other, when output is large and only a summary matters, or when the model
needs one answer computed over many items.

It is off by default. `/codemode on` and `/settings tools.codemode on` change
the same setting. The next model request in each session that permits the tool
picks up the change without a restart. Bare `/codemode` toggles it. Use
`/codemode off` or reset `tools.codemode` in `/settings` to turn it off.

While it is on, the system prompt explains when to use it, with an example,
and tells the model to keep calling tools directly, in parallel, when it wants
to read their full output.

## The sandbox

Scripts run in a [Dune](https://hexdocs.pm/dune) sandbox: pure Elixir only,
including the string-only `Path` helpers such as `Path.basename/1` and
`Path.join/2`. No files, processes or network. Scripts are capped in
reductions and memory and bounded by the tool timeout.

The only way out is the `Tools` module:

```elixir
Tools.call("read", %{"path" => "mix.exs"})
# the tool's text output, or the script stops with the tool's error

Tools.try_call("read", %{"path" => "missing.exs"})
# {:ok, text} or {:error, message}, so the script can carry on

Tools.many([{"read", %{"path" => "a.ex"}}, {"read", %{"path" => "b.ex"}}])
# runs the calls concurrently (one per scheduler at a time),
# returns {:ok, text} or {:error, message} per call, in order
```

The model gets the script's stdout followed by `=> <last value>`, capped like
`bash` output. The script also receives only what each nested tool returns:
`read` can return one page and `bash` can return just the tail. For an exact
count, follow every page or count in the command itself.

## Nested calls

Calls made from a script show in the transcript as `<call id>/<n>`. They go
through hooks and permission rules exactly like direct calls, and they cannot
run `codemode` itself. A skill loaded or an image returned by a nested call
reaches the model as it would from a direct call.

Only the script's own result is saved; its nested calls are listed in that
result's `metadata["nested_calls"]`.

A script can also run in the background; see
[Background Jobs](background-jobs.md).
