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

The model gets the script's stdout followed by `=> <last value>`. Two limits
can shorten the result:

- `[last value abbreviated ...]` means Yach detected the sandbox's ellipsis in
  the displayed value. Compute counts inside the script or use `IO.puts` to
  print the slice you need.
- `[output truncated ...]` means Yach kept only the tail of the combined
  output. The configured byte limit applies even to a single long line.

The script also receives only what each nested tool returns:
`read` can return one page and `bash` can return just the tail. For an exact
count, follow every page or count in the command itself.

## Nested calls

Calls made from a script show in the transcript as `<call id>/<n>`. They go
through hooks and permission rules exactly like direct calls, and they cannot
run `codemode` itself. A skill loaded or an image returned by a nested call
reaches the model as it would from a direct call.

Only the script's own result is saved; its nested calls are listed in that
result's `metadata["nested_calls"]`.

`metadata["codemode"]` records two byte counts on the script result, or on
the completion notice for a background job:

- `nested_bytes`: total text bytes in nested replies, including errors, after
  each tool's own output limits. Images are not counted.
- `output_bytes`: bytes of the formatted script output, including any
  truncation notice, without the background job header.

For example, 10,000 nested bytes and 500 output bytes mean the script returned
95% less text. This measures text volume, not token savings. It excludes the
script source and doesn't account for caching. No nested output is stored for
these counters.

A script can also run in the background; see
[Background Jobs](background-jobs.md).
