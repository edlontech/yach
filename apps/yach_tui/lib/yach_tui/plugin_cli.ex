defmodule YachTui.PluginCLI do
  @moduledoc """
  The `yach plugins` command line. The release runs it as `yach plugins ...`
  and a checkout as `mix yach plugins ...`.

      yach plugins add NAME [REQUIREMENT] [--github REPO | --git URL | --path DIR]
                            [--tag TAG | --branch BRANCH | --ref REF] [--project]
      yach plugins remove NAME [--project]
      yach plugins install
      yach plugins update NAME
      yach plugins list

  `add` builds the plugin and, once the build works, writes it to
  `~/.yach/plugins.exs` (the project's file with `--project`); `remove` takes
  it out again. `install` builds every declared plugin that is not installed
  yet, `update` rebuilds one against fresh dependencies and `list` prints each
  plugin's scope and status. All take `--cwd DIR` (default: the current
  directory). Starting the application also boots the installed global
  plugins.

  When the project's `plugins.exs` would be read or written and the project
  is not trusted, it asks on the terminal before granting trust; declining
  continues with global plugins only. Mix output from builds streams to
  `into:`.

  Options exist for tests: `plugins:` (default `Yach.Plugins`), `trust:`
  (default `Yach.ProjectTrust`), `gets:` (default `IO.gets/1`) and `into:`
  (default `IO.stream()`).
  """

  @usage "usage: yach plugins add <name> [requirement] [--github|--git|--path ...] [--project] | " <>
           "remove <name> [--project] | install | update <name> | list [--cwd DIR]"
  @wait 10_000
  @source [:github, :git, :path, :tag, :branch, :ref]

  @doc "Runs one subcommand, printing its outcome."
  @spec main([String.t()], keyword()) :: :ok | {:error, String.t()}
  def main(argv, opts \\ []) do
    switches = [cwd: :string, project: :boolean] ++ Enum.map(@source, &{&1, :string})
    {parsed, args} = OptionParser.parse!(argv, strict: switches)
    cwd = Path.expand(parsed[:cwd] || File.cwd!())
    plugins = Keyword.get(opts, :plugins, Yach.Plugins)
    into = Keyword.get(opts, :into, IO.stream())
    trust(cwd, parsed[:project] == true, opts)

    case args do
      ["add", name | requirement] when length(requirement) <= 1 ->
        with {:ok, entry} <- entry(name, List.first(requirement), parsed) do
          added(name, plugins.add(cwd, entry, into: into, project: parsed[:project]))
        end

      ["remove", name] ->
        removed(name, plugins.remove(cwd, name, project: parsed[:project]))

      ["install"] ->
        report(plugins.install(cwd, into: into))

      ["update", id] ->
        report(plugins.update(cwd, id, into: into))

      ["list"] ->
        list(plugins, cwd)

      _ ->
        {:error, @usage}
    end
  end

  defp entry(name, requirement, parsed) do
    source =
      for {key, value} <- parsed, key in @source do
        {key, if(key == :path, do: Path.expand(value), else: value)}
      end

    cond do
      not (name =~ ~r/\A[a-z][a-z0-9_]*\z/) ->
        {:error, "plugins: invalid plugin name #{name}; use the plugin's OTP application name"}

      source == [] and is_nil(requirement) ->
        {:error, "plugins: give a version requirement or one of --github, --git, --path"}

      # The name was checked above; it becomes the Mix dependency name.
      source == [] ->
        {:ok, {String.to_atom(name), requirement}}

      is_nil(requirement) ->
        {:ok, {String.to_atom(name), source}}

      true ->
        {:ok, {String.to_atom(name), requirement, source}}
    end
  end

  defp added(name, {:ok, file}) do
    IO.puts("#{name}: installed and added to #{file}")
  end

  defp added(name, {:error, {stage, message}}) when is_atom(stage) and is_binary(message),
    do: {:error, "#{name}: failed at #{stage}: #{message}"}

  defp added(_name, error), do: failed(error)

  defp removed(name, {:ok, file}), do: IO.puts("#{name}: removed from #{file}")

  defp removed(name, {:error, :not_declared}),
    do: {:error, "plugins: #{name} is not declared there; try with or without --project"}

  defp removed(_name, error), do: failed(error)

  defp failed({:error, :untrusted_project}), do: {:error, "plugins: the project is not trusted"}
  defp failed({:error, message}) when is_binary(message), do: {:error, "plugins: #{message}"}
  defp failed({:error, reason}), do: {:error, "plugins: #{inspect(reason)}"}

  defp trust(cwd, project?, opts) do
    trust = Keyword.get(opts, :trust, Yach.ProjectTrust)
    gets = Keyword.get(opts, :gets, &IO.gets/1)
    declared? = File.exists?(Path.join(cwd, ".yach/plugins.exs"))

    if (declared? or project?) and not trust.trusted?(cwd) do
      prompt =
        "Trust #{cwd}? Its .yach/plugins.exs will be read and its plugins built. [y/N] "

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
