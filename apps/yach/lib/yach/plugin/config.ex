defmodule Yach.Plugin.Config do
  @moduledoc """
  Reads and rewrites a `plugins.exs`.

  The file is data, not code. It is parsed and never evaluated, so anything
  but literal values is an error, and Yach can rewrite it for
  `yach plugins add` and `yach plugins remove`. It holds a map:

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

  Rewriting keeps every entry and key as written but not comments.
  """

  @type declaration :: %{id: String.t(), dep: tuple(), disable_hooks: [String.t()]}

  @credentials ~r{(://[^/@]+:[^/@]+@)|(^https?://[^/@]+@)}i

  @doc "Reads `path`; a missing or empty file is `%{safety: true, plugins: []}`."
  @spec load(Path.t()) ::
          {:ok, %{safety: boolean(), plugins: [declaration()]}} | {:error, String.t()}
  def load(path) do
    with {:ok, raw} <- read(path), do: normalize(raw, Path.dirname(path))
  end

  @doc """
  Adds `entry` to the file at `path`, replacing the entry of the same plugin
  if there is one, and creates the file when missing. Nothing is written when
  the result would not load.
  """
  @spec put(Path.t(), tuple()) :: :ok | {:error, String.t()}
  def put(path, entry) when is_tuple(entry) do
    id = elem(entry, 0)

    update(path, fn plugins ->
      if Enum.any?(plugins, &same_id?(&1, id)),
        do: {:ok, Enum.map(plugins, &if(same_id?(&1, id), do: entry, else: &1))},
        else: {:ok, plugins ++ [entry]}
    end)
  end

  @doc "Removes the entry of plugin `id` from the file at `path`."
  @spec delete(Path.t(), String.t()) :: :ok | {:error, :not_declared | String.t()}
  def delete(path, id) do
    update(path, fn plugins ->
      case Enum.reject(plugins, &same_id?(&1, id)) do
        ^plugins -> {:error, :not_declared}
        rest -> {:ok, rest}
      end
    end)
  end

  defp same_id?(entry, id) when is_tuple(entry) and tuple_size(entry) > 0,
    do: to_string(elem(entry, 0)) == to_string(id)

  defp same_id?(_entry, _id), do: false

  defp update(path, fun) do
    with {:ok, raw} <- read(path),
         true <- is_map(raw) || {:error, "plugins.exs must hold a map"},
         plugins = Map.get(raw, :plugins, []),
         true <- is_list(plugins) || {:error, "plugins must be a list"},
         {:ok, plugins} <- fun.(plugins),
         raw = Map.put(raw, :plugins, plugins),
         {:ok, _config} <- normalize(raw, Path.dirname(path)) do
      write(path, raw)
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, text} -> parse(text, path)
      {:error, :enoent} -> {:ok, %{}}
      {:error, reason} -> {:error, "#{path}: #{:file.format_error(reason)}"}
    end
  end

  defp parse(text, path) do
    case Code.string_to_quoted(text) do
      {:ok, {:__block__, _meta, []}} ->
        {:ok, %{}}

      {:ok, quoted} ->
        if Macro.quoted_literal?(quoted),
          do: {:ok, quoted |> Code.eval_quoted() |> elem(0)},
          else: {:error, "#{path}: only literal values are allowed; the file is data, not code"}

      {:error, {_meta, message, token}} ->
        {:error, "syntax error in #{path}: #{inspect(message)}#{token}"}
    end
  end

  # Entries are printed one by one: a whole list of `{name, source}` pairs
  # would come out as a keyword list instead of Mix dependency tuples.
  defp write(path, raw) do
    plugins = Enum.map_join(raw.plugins, ", ", &inspect(&1, limit: :infinity))
    rest = for {key, value} <- Map.delete(raw, :plugins), do: "#{key}: #{inspect(value)}, "
    text = Code.format_string!("%{#{rest}plugins: [#{plugins}]}")
    tmp = path <> ".tmp"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, [text, ?\n]),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, reason} -> {:error, "#{path}: #{:file.format_error(reason)}"}
    end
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

  defp normalize(_other, _dir), do: {:error, "plugins.exs must hold a map"}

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

  @doc "Checks one plugin entry and returns its declaration, resolving a relative `path:` against `dir`."
  @spec declaration(term(), Path.t()) :: {:ok, declaration()} | {:error, String.t()}
  def declaration(entry, dir)

  def declaration(entry, _dir) when is_tuple(entry) and elem(entry, 0) == :mcp,
    do: {:error, "mcp is a reserved plugin id"}

  def declaration({id, requirement}, _dir) when is_atom(id) and is_binary(requirement),
    do: {:ok, %{id: Atom.to_string(id), dep: {id, requirement}, disable_hooks: []}}

  def declaration({id, opts} = entry, dir) when is_atom(id) and is_list(opts) do
    with {:ok, opts, disabled} <- options(entry, opts, dir),
         do: {:ok, %{id: Atom.to_string(id), dep: {id, opts}, disable_hooks: disabled}}
  end

  def declaration({id, requirement, opts} = entry, dir)
      when is_atom(id) and is_binary(requirement) and is_list(opts) do
    with {:ok, opts, disabled} <- options(entry, opts, dir),
         do:
           {:ok, %{id: Atom.to_string(id), dep: {id, requirement, opts}, disable_hooks: disabled}}
  end

  def declaration(entry, _dir), do: {:error, "invalid plugin entry #{inspect(entry)}"}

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
