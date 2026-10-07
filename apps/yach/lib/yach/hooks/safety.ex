defmodule Yach.Hooks.Safety do
  @moduledoc """
  The built-in final blocking hook.

  Every built-in `bash` call needs confirmation, not only commands guessed to
  be dangerous. `edit` and `write` need confirmation when their target, after
  following symlinks, lies outside the session's project root; a target that
  cannot be resolved is denied rather than approved blind. Other tools pass:
  their effects are a matter for policy hooks, not for core safety.
  """
  @behaviour Yach.Hook

  @impl true
  def call("before_tool_call", %{"tool" => "bash", "arguments" => arguments}, context),
    do: confirm(context, "Run command?\n" <> command(arguments))

  def call("before_tool_call", %{"tool" => tool, "arguments" => %{"path" => path}}, context)
      when tool in ["write", "edit"] and is_binary(path) do
    root = context.cwd

    case Yach.Path.resolve(path, root) do
      {:ok, resolved} ->
        if Yach.Path.within?(resolved, resolved_root(root)),
          do: :ok,
          else: confirm(context, "Write outside project?\n" <> resolved)

      {:error, reason} ->
        {:deny, "cannot resolve path: #{inspect(reason)}"}
    end
  end

  def call(_event, _payload, _context), do: :ok

  defp command(%{"command" => command}) when is_binary(command), do: command
  defp command(arguments), do: inspect(arguments)

  defp resolved_root(root) do
    case Yach.Path.resolve(root, root) do
      {:ok, resolved} -> resolved
      {:error, _} -> root
    end
  end

  defp confirm(context, prompt) do
    case Yach.UI.confirm(context, prompt, timeout: 120_000) do
      {:ok, true} -> :ok
      {:ok, false} -> {:deny, "user declined"}
      {:error, reason} -> {:error, reason}
    end
  end
end
