defmodule Yach.Tools.Codemode do
  @moduledoc """
  Runs a model-written Elixir script in a `Dune` sandbox where the only way
  out is `Tools.call/2` and `Tools.many/1`, which run the session's other
  tools through the normal hook and permission pipeline. The model sees only
  what the script prints and its last value, so a script can chain calls and
  filter large output before it reaches the context.

  The script runs with the deadline of the tool call, or as a background job
  (`Yach.Session.Jobs.start_script/2`) with the job timeout. Dune checks the
  reduction limit in a busy loop for the whole evaluation, so a script
  blocked on a long nested call keeps one scheduler spinning; the tool is
  opt-in (`/codemode`) for that reason among others.
  """
  @behaviour Yach.Tool

  @max_length 50_000
  @max_reductions 500_000_000
  @max_heap_words 4_000_000

  @impl true
  def spec do
    {max_lines, _bytes} = Yach.Tool.Output.limits()

    %Sycophant.Tool{
      name: "codemode",
      description: """
      Run an Elixir script that calls other tools, to chain calls or filter large output before it reaches you. \
      Sandboxed: pure Elixir only (Enum, String, Regex, Map, JSON, IO.puts), no alias, import, try, processes, files or network. \
      `Tools.call("name", %{"arg" => value})` runs a tool and returns its text output; it raises and ends the script if the tool fails. \
      `Tools.many([{"name", args}, ...])` runs several at once and returns `[{:ok, text} | {:error, message}]` in order. \
      Arguments must be maps with string keys. Nested calls obey the same permissions as direct calls and cannot run codemode. \
      You receive the script's stdout followed by `=> <last value>`, limited to the last #{max_lines} lines / 50KB. \
      Set background: true to run the script as a background job; you are notified when it finishes. \
      For a long command, start `bash` with `background: true` and use `jobs` `wait` instead of a long nested `bash` call.\
      """,
      parameters: %{
        "type" => "object",
        "properties" => %{
          "code" => %{"type" => "string", "description" => "Elixir source"},
          "background" => %{"type" => "boolean"}
        },
        "required" => ["code"]
      },
      function: nil,
      strict: false
    }
  end

  @impl true
  def call(%{"code" => code, "background" => true}, context) when is_binary(code) do
    {:ok, id} = Yach.Session.Jobs.start_script(context, code)
    {:ok, %{summary: summary}} = Yach.Session.Jobs.output(context.session_id, id)

    {:ok,
     "job #{id} started (codemode): #{summary}. Use the jobs tool to check it; you will be notified when it finishes."}
  end

  def call(%{"code" => code}, context) when is_binary(code) do
    now = System.monotonic_time(:millisecond)
    deadline = Map.get(context, :deadline_ms) || now + 120_000
    target = %{server: context.server, parent_id: context.tool_call_id, deadline_ms: deadline}
    run(code, target, max(deadline - now, 1))
  end

  def call(_, _), do: {:error, "missing code"}

  @doc """
  Runs `code` with `target` as the parent of its nested calls, for at most
  `timeout_ms`, and returns the script's output.
  """
  @spec run(String.t(), Yach.Codemode.Bridge.target(), pos_integer()) ::
          {:ok, String.t()} | {:error, String.t()}
  def run(code, target, timeout_ms) do
    token = Base.url_encode64(:crypto.strong_rand_bytes(12))
    {:ok, _owner} = Registry.register(Yach.Codemode.Registry, token, target)

    try do
      (prelude(token) <> code)
      |> Dune.eval_string(
        allowlist: Yach.Codemode.Allowlist,
        timeout: timeout_ms,
        max_length: @max_length + byte_size(prelude(token)),
        max_reductions: @max_reductions,
        max_heap_size: @max_heap_words
      )
      |> format()
    after
      Registry.unregister(Yach.Codemode.Registry, token)
    end
  end

  # A Dune fake module on one line, so the script calls `Tools.call/2` without
  # the token and its line numbers are off by one at most.
  defp prelude(token) do
    "defmodule Tools do " <>
      "def call(name, args), do: Yach.Codemode.Bridge.call(#{inspect(token)}, name, args); " <>
      "def many(calls), do: Yach.Codemode.Bridge.many(#{inspect(token)}, calls) end\n"
  end

  defp format(%Dune.Success{stdio: stdio, inspected: inspected}),
    do: {:ok, Yach.Tool.Output.tail(stdio <> "=> " <> inspected)}

  defp format(%Dune.Failure{type: type, message: message, stdio: stdio}),
    do: {:error, Yach.Tool.Output.tail(stdio <> "Script failed (#{type}): #{message}")}
end
