defmodule YachTui.PluginCLI do
  @moduledoc """
  The `yach plugins` command line: `install`, `update <id>` and `list`, each
  with an optional `--cwd DIR` (default: the current directory). The release
  runs it as `yach plugins ...` and a checkout as `mix yach plugins ...`.

  `install` builds every declared plugin that is not installed yet, `update`
  rebuilds one against fresh dependencies and `list` prints each plugin's
  scope and status. Starting the application also boots the installed global
  plugins.

  When `DIR/.yach/plugins.exs` exists and the project is not trusted, it asks
  on the terminal before granting trust; declining continues with global
  plugins only. Mix output from builds streams to `into:`.

  Options exist for tests: `plugins:` (default `Yach.Plugins`), `trust:`
  (default `Yach.ProjectTrust`), `gets:` (default `IO.gets/1`) and `into:`
  (default `IO.stream()`).
  """

  @usage "usage: yach plugins install | update <id> | list [--cwd DIR]"
  @wait 10_000

  @doc "Runs one subcommand, printing its outcome."
  @spec main([String.t()], keyword()) :: :ok | {:error, String.t()}
  def main(argv, opts \\ []) do
    {parsed, args} = OptionParser.parse!(argv, strict: [cwd: :string])
    cwd = Path.expand(parsed[:cwd] || File.cwd!())
    plugins = Keyword.get(opts, :plugins, Yach.Plugins)
    into = Keyword.get(opts, :into, IO.stream())

    case args do
      ["install"] ->
        trust(cwd, opts)
        report(plugins.install(cwd, into: into))

      ["update", id] ->
        trust(cwd, opts)
        report(plugins.update(cwd, id, into: into))

      ["list"] ->
        trust(cwd, opts)
        list(plugins, cwd)

      _ ->
        {:error, @usage}
    end
  end

  defp trust(cwd, opts) do
    trust = Keyword.get(opts, :trust, Yach.ProjectTrust)
    gets = Keyword.get(opts, :gets, &IO.gets/1)

    if File.exists?(Path.join(cwd, ".yach/plugins.exs")) and not trust.trusted?(cwd) do
      prompt =
        "Trust #{cwd}? Its .yach/plugins.exs will be evaluated and its plugins built. [y/N] "

      answer = prompt |> gets.() |> to_string() |> String.trim() |> String.downcase()

      if answer in ["y", "yes"],
        do: trust.grant(cwd),
        else: IO.puts("Skipping project plugins.")
    end
  end

  defp report({:ok, results}) do
    Enum.each(results, fn {id, result} -> IO.puts(result_line(id, result)) end)

    if Enum.all?(results, &(elem(&1, 1) == :ok)),
      do: :ok,
      else: {:error, "some plugins failed to build"}
  end

  defp report({:error, :unknown_plugin}), do: {:error, "plugins: no such plugin is declared"}
  defp report({:error, reason}), do: {:error, "plugins: #{inspect(reason)}"}

  defp result_line(id, :ok), do: "#{id}: installed"

  defp result_line(id, {:error, {stage, message}}) when is_atom(stage) and is_binary(message),
    do: "#{id}: failed at #{stage}: #{message}"

  defp result_line(id, {:error, reason}), do: "#{id}: failed: #{inspect(reason)}"

  defp list(plugins, cwd) do
    plugins.subscribe(cwd)
    plugins.reload(cwd)

    case settled(plugins, cwd, System.monotonic_time(:millisecond) + @wait) do
      [] -> IO.puts("no plugins declared")
      entries -> Enum.each(entries, &IO.puts(line(&1)))
    end
  end

  defp settled(plugins, cwd, deadline) do
    entries = plugins.list(cwd)
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining > 0 and Enum.any?(entries, &(&1.status in [:pending, :booting])) do
      receive do
        {:plugins, :changed} -> settled(plugins, cwd, deadline)
      after
        remaining -> plugins.list(cwd)
      end
    else
      entries
    end
  end

  defp line(%{reason: nil} = entry), do: "#{entry.id} (#{entry.scope}): #{entry.status}"
  defp line(entry), do: "#{entry.id} (#{entry.scope}): #{entry.status}: #{entry.reason}"
end
