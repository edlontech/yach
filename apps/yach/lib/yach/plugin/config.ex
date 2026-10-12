defmodule Yach.Plugin.Config do
  @moduledoc """
  Loads a `plugins.exs` into plain declarations.

  The file is trusted executable configuration evaluated with
  `Code.eval_file/1` inside a bounded task. It returns a map:

      %{
        safety: true,
        plugins: [
          {:my_plugin, "~> 1.0"},
          {:local_plugin, path: "../local_plugin", disable_hooks: ["noisy"]}
        ]
      }

  Each plugin entry is an ordinary Mix dependency tuple. Yach removes its own
  `disable_hooks:` key and resolves a relative `path:` against the config
  file's directory; everything else is handed to Mix verbatim, so Hex, git,
  `github:` and `path:` sources behave exactly as Mix defines them.
  """

  @type declaration :: %{id: String.t(), dep: tuple(), disable_hooks: [String.t()]}

  @credentials ~r{(://[^/@]+:[^/@]+@)|(^https?://[^/@]+@)}i

  @doc """
  Evaluates `path`; a missing file is `%{safety: true, plugins: []}`. Option
  `timeout:` defaults to 10 s.
  """
  @spec load(Path.t(), keyword()) ::
          {:ok, %{safety: boolean(), plugins: [declaration()]}} | {:error, String.t()}
  def load(path, opts) do
    if File.regular?(path) do
      with {:ok, value} <- evaluate(path, Keyword.get(opts, :timeout, 10_000)),
           do: normalize(value, Path.dirname(path))
    else
      {:ok, %{safety: true, plugins: []}}
    end
  end

  @doc """
  Evaluates the Elixir file at `path` in a task bounded by `timeout` ms.
  Raises, throws, exits and timeouts become `{:error, message}`.
  """
  @spec evaluate(Path.t(), timeout()) :: {:ok, term()} | {:error, String.t()}
  def evaluate(path, timeout) do
    task = Task.async(fn -> safe_eval(path) end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, reason} -> {:error, "#{path}: #{inspect(reason)}"}
      nil -> {:error, "timed out evaluating #{path}"}
    end
  end

  defp safe_eval(path) do
    {value, _binding} = Code.eval_file(path)
    {:ok, value}
  catch
    kind, reason -> {:error, "#{path}: #{Exception.format_banner(kind, reason)}"}
  end

  defp normalize(%{} = config, dir) do
    with :ok <- known_keys(config),
         plugins = Map.get(config, :plugins, []),
         true <- is_list(plugins) || {:error, "plugins must be a list"},
         safety = Map.get(config, :safety, true),
         true <- is_boolean(safety) || {:error, "safety must be true or false"},
         {:ok, declarations} <- declarations(plugins, dir) do
      {:ok, %{safety: safety, plugins: declarations}}
    end
  end

  defp normalize(_other, _dir), do: {:error, "plugins.exs must return a map"}

  defp known_keys(config) do
    case Map.keys(config) -- [:plugins, :safety] do
      [] -> :ok
      extra -> {:error, "unknown config keys #{inspect(extra)}"}
    end
  end

  defp declarations(plugins, dir) do
    Enum.reduce_while(plugins, {:ok, []}, fn entry, {:ok, acc} ->
      with {:ok, declaration} <- declaration(entry, dir),
           false <- Enum.any?(acc, &(&1.id == declaration.id)) do
        {:cont, {:ok, acc ++ [declaration]}}
      else
        true -> {:halt, {:error, "duplicate plugin id #{elem(entry, 0)}"}}
        error -> {:halt, error}
      end
    end)
  end

  defp declaration(entry, _dir) when is_tuple(entry) and elem(entry, 0) == :mcp,
    do: {:error, "mcp is a reserved plugin id"}

  defp declaration({id, requirement}, _dir) when is_atom(id) and is_binary(requirement),
    do: {:ok, %{id: Atom.to_string(id), dep: {id, requirement}, disable_hooks: []}}

  defp declaration({id, opts} = entry, dir) when is_atom(id) and is_list(opts) do
    with {:ok, opts, disabled} <- options(entry, opts, dir),
         do: {:ok, %{id: Atom.to_string(id), dep: {id, opts}, disable_hooks: disabled}}
  end

  defp declaration({id, requirement, opts} = entry, dir)
       when is_atom(id) and is_binary(requirement) and is_list(opts) do
    with {:ok, opts, disabled} <- options(entry, opts, dir),
         do:
           {:ok, %{id: Atom.to_string(id), dep: {id, requirement, opts}, disable_hooks: disabled}}
  end

  defp declaration(entry, _dir), do: {:error, "invalid plugin entry #{inspect(entry)}"}

  defp options(entry, opts, dir) do
    with true <- Keyword.keyword?(opts) || {:error, "invalid plugin entry #{inspect(entry)}"},
         do: hooks_and_source(elem(entry, 0), opts, dir)
  end

  defp hooks_and_source(id, opts, dir) do
    {disabled, opts} = Keyword.pop(opts, :disable_hooks, [])
    url = opts[:git] || opts[:github]

    cond do
      not (is_list(disabled) and Enum.all?(disabled, &is_binary/1)) ->
        {:error, "disable_hooks for #{id} must be a list of strings"}

      is_binary(url) and url =~ @credentials ->
        {:error, "credentials in source URL for #{id}"}

      is_binary(opts[:path]) ->
        {:ok, Keyword.put(opts, :path, Path.expand(opts[:path], dir)), disabled}

      true ->
        {:ok, opts, disabled}
    end
  end
end
