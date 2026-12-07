defmodule Yach.Tools.Compact do
  @moduledoc """
  Lets the model compact its own history with a summary it writes.

  The tool only hands the summary to the caller's session server. Compaction
  cannot run while tool calls are in flight, so the server compacts before the
  turn's next model request: the summary replaces older history as the marker
  and the recent tail stays verbatim, as with `/compact`. Compaction hooks still
  run, and a hook-supplied summary wins. A turn that ends first drops the
  request.
  """
  @behaviour Yach.Tool

  @default_wait 5_000

  @impl true
  def spec do
    %Sycophant.Tool{
      name: "compact",
      description:
        "Replace older history with a summary you write, to free context before your next " <>
          "request. The most recent messages and the task list stay verbatim, so the summary " <>
          "covers older work. Keep only what you still need: goal and latest user request, " <>
          "decisions and constraints, files touched, current state, next steps. Use it at a " <>
          "natural break, such as after finishing a task, when the context line shows the " <>
          "window filling.",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "summary" => %{"type" => "string", "description" => "Markdown summary of older history"}
        },
        "required" => ["summary"]
      },
      function: nil,
      strict: false
    }
  end

  @impl true
  def call(%{"summary" => summary}, %{server: server} = context)
      when is_binary(summary) and summary != "" do
    GenServer.call(server, {:compact_request, summary}, wait(context))
  end

  def call(_arguments, _context), do: {:error, "summary must be a non-empty string"}

  defp wait(%{deadline_ms: deadline}) when is_integer(deadline),
    do: max(deadline - System.monotonic_time(:millisecond), 1)

  defp wait(_context), do: @default_wait
end
