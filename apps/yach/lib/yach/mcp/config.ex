defmodule Yach.MCP.Config do
  @moduledoc """
  Loads one scope directory's MCP server declarations.

  Two files are read, either may be missing:

    * `<dir>/.yach/mcp.exs`, trusted Elixir evaluated in a bounded task, returning
      `%{servers: [id: [transport: ..., ...]]}`. Unknown keys are errors.
    * `<dir>/<json_name>`, the standard `{"mcpServers": {...}}` file. Entries with
      `type` absent or `"stdio"` and `type: "http"` load, and an entry without a
      `type` that has a `url` but no `command` is http; anything else is a
      warning and that entry is skipped. Values written exactly as `${NAME}` or
      `${NAME:-default}` become environment references.

  A stdio server runs in `cwd:` resolved against `dir`, or in `dir` when unset.

  A JSON entry may set `"lifecycle": "keep_alive"` (or `"lazy"`, the default),
  a Yach extension to the format.

  An http transport may carry `oauth: [client_id: value, client_secret: value]`
  (`"oauth": {"clientId", "clientSecret"}` in JSON) for servers that need a
  pre-registered OAuth client; both default to nil.

  Header, env and oauth values stay as literals or `{:env, name}` references until
  `resolve/1` reads them when a client starts, so declarations and their
  `digest` never hold a resolved secret. On an id collision the `mcp.exs` entry
  wins and a warning is reported.
  """

  @type value :: String.t() | {:env, String.t()} | {:env, String.t(), String.t()}
  @type transport ::
          {:stdio,
           %{
             command: String.t(),
             args: [value()],
             env: %{String.t() => value()},
             cwd: Path.t()
           }}
          | {:http,
             %{
               url: value(),
               headers: %{String.t() => value()},
               oauth: %{client_id: value() | nil, client_secret: value() | nil}
             }}
  @type declaration :: %{
          id: String.t(),
          transport: transport(),
          direct_tools: [String.t()],
          confirm: :all | :destructive | :none,
          lifecycle: :lazy | :keep_alive,
          idle_timeout: pos_integer(),
          call_timeout: pos_integer(),
          start_timeout: pos_integer(),
          digest: String.t()
        }
  @type report :: %{declarations: [declaration()], warnings: [String.t()]}

  @id ~r/^[a-z0-9_-]+$/
  @env_ref ~r/^\$\{([A-Za-z_][A-Za-z0-9_]*)(?::-(.*))?\}$/s
  @defaults [
    direct_tools: [],
    confirm: :destructive,
    lifecycle: :lazy,
    idle_timeout: 600_000,
    call_timeout: 60_000,
    start_timeout: 30_000
  ]

  @doc """
  Loads `<dir>/.yach/mcp.exs` and `<dir>/<json_name>` (a path relative to
  `dir`). An unreadable or malformed file is an error for the whole call;
  skipped entries are reported in `warnings`. Option `timeout:` bounds the
  `mcp.exs` evaluation, default 10 s.
  """
  @spec load(Path.t(), String.t(), keyword()) :: {:ok, report()} | {:error, String.t()}
  def load(dir, json_name, opts) do
    with {:ok, exs} <- load_exs(dir, Keyword.get(opts, :timeout, 10_000)),
         {:ok, json} <- load_json(dir, Path.join(dir, json_name)) do
      {:ok, merge(exs, json)}
    end
  end

  @doc "Resolves a literal or an environment reference to its string value."
  @spec resolve(value()) :: {:ok, String.t()} | {:error, String.t()}
  def resolve(value) when is_binary(value), do: {:ok, value}
  def resolve({:env, name, default}), do: {:ok, System.get_env(name, default)}

  def resolve({:env, name}) do
    case System.get_env(name) do
      nil -> {:error, "missing environment variable #{name}"}
      value -> {:ok, value}
    end
  end

  @doc """
  Evaluates the trusted Elixir file at `path` in a task bounded by `timeout`
  ms. Raises, throws, exits and timeouts become `{:error, message}` naming the
  path.
  """
  @spec evaluate(Path.t(), pos_integer()) :: {:ok, term()} | {:error, String.t()}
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

  defp load_exs(dir, timeout) do
    path = Path.join([dir, ".yach", "mcp.exs"])

    with true <- File.regular?(path) || {:ok, {[], []}},
         {:ok, value} <- evaluate(path, timeout),
         {:ok, entries} <- exs_entries(value, dir) do
      {:ok, split(entries)}
    else
      {:invalid, message} -> {:error, "#{path}: #{message}"}
      other -> other
    end
  end

  defp exs_entries(value, dir) do
    with {:ok, servers} <- exs_servers(value) do
      entries = Enum.map(servers, fn {id, opts} -> exs_entry(Atom.to_string(id), opts, dir) end)

      case Enum.find(entries, &match?({:error, _}, &1)) do
        nil -> {:ok, entries}
        {:error, message} -> {:invalid, message}
      end
    end
  end

  defp exs_servers(%{servers: servers} = config) when map_size(config) == 1 do
    if Keyword.keyword?(servers),
      do: {:ok, servers},
      else: {:invalid, "servers must be a keyword list"}
  end

  defp exs_servers(_value), do: {:invalid, "mcp.exs must return %{servers: keyword}"}

  defp exs_entry(id, opts, dir) do
    with :ok <- check_id(id),
         true <- Keyword.keyword?(opts) || {:error, "#{id}: entry must be a keyword list"},
         {:ok, opts} <- validate(id, opts, [:transport | @defaults]),
         :ok <- check_options(id, opts),
         {:ok, transport} <- exs_transport(id, opts[:transport], dir) do
      {:ok, declaration(id, transport, opts)}
    end
  end

  defp exs_transport(id, {:stdio, opts}, dir) when is_list(opts) do
    with {:ok, opts} <- validate(id, opts, [:command, args: [], env: %{}, cwd: nil]),
         true <-
           (is_binary(opts[:command]) and values?(opts[:args]) and value_map?(opts[:env])) ||
             {:error, "#{id}: invalid stdio transport"},
         true <-
           (is_nil(opts[:cwd]) or is_binary(opts[:cwd])) ||
             {:error, "#{id}: cwd must be a string"} do
      cwd = Path.expand(opts[:cwd] || ".", dir)
      {:ok, {:stdio, %{command: opts[:command], args: opts[:args], env: opts[:env], cwd: cwd}}}
    end
  end

  defp exs_transport(id, {:http, opts}, _dir) when is_list(opts) do
    with {:ok, opts} <- validate(id, opts, [:url, headers: %{}, oauth: []]),
         true <-
           (value?(opts[:url]) and value_map?(opts[:headers]) and Keyword.keyword?(opts[:oauth])) ||
             {:error, "#{id}: invalid http transport"},
         {:ok, oauth} <- validate(id, opts[:oauth], client_id: nil, client_secret: nil),
         true <-
           Enum.all?(oauth, fn {_key, value} -> is_nil(value) or value?(value) end) ||
             {:error, "#{id}: invalid oauth settings"} do
      {:ok, {:http, %{url: opts[:url], headers: opts[:headers], oauth: Map.new(oauth)}}}
    end
  end

  defp exs_transport(id, _transport, _dir),
    do: {:error, "#{id}: transport must be {:stdio, opts} or {:http, opts}"}

  defp validate(id, opts, allowed) do
    case Keyword.validate(opts, allowed) do
      {:ok, opts} ->
        {:ok, opts}

      {:error, unknown} ->
        {:error, "#{id}: unknown keys #{Enum.map_join(unknown, ", ", &inspect/1)}"}
    end
  end

  defp check_options(id, opts) do
    Enum.find_value(opts, :ok, fn {key, value} ->
      unless valid_option?(key, value), do: {:error, "#{id}: invalid #{key} #{inspect(value)}"}
    end)
  end

  defp valid_option?(:transport, _value), do: true
  defp valid_option?(:direct_tools, value), do: is_list(value) and Enum.all?(value, &is_binary/1)
  defp valid_option?(:confirm, value), do: value in [:all, :destructive, :none]
  defp valid_option?(:lifecycle, value), do: value in [:lazy, :keep_alive]
  defp valid_option?(_timeout, value), do: is_integer(value) and value > 0

  defp load_json(dir, path) do
    with true <- File.regular?(path) || {:ok, {[], []}},
         {:ok, body} <- read(path),
         {:ok, decoded} <- decode(body),
         {:ok, servers} <- json_servers(decoded) do
      {:ok,
       servers
       |> Enum.sort()
       |> Enum.map(fn {id, entry} -> json_entry(id, entry, dir) end)
       |> split()}
    else
      {:error, message} -> {:error, "#{path}: #{message}"}
      ok -> ok
    end
  end

  defp read(path) do
    with {:error, reason} <- File.read(path),
         do: {:error, :file.format_error(reason) |> to_string()}
  end

  defp decode(body) do
    with {:error, reason} <- JSON.decode(body), do: {:error, "invalid JSON #{inspect(reason)}"}
  end

  defp json_servers(%{"mcpServers" => %{} = servers}), do: {:ok, servers}
  defp json_servers(_decoded), do: {:error, ~s|expected {"mcpServers": {...}}|}

  defp json_entry(id, entry, dir) do
    with :ok <- check_id(id),
         true <- is_map(entry) || {:warn, "#{id}: entry must be an object"},
         {:ok, transport} <- json_transport(id, entry["type"], entry, dir),
         {:ok, lifecycle} <- json_lifecycle(id, Map.get(entry, "lifecycle", "lazy")) do
      {:ok, declaration(id, transport, Keyword.put(@defaults, :lifecycle, lifecycle))}
    else
      {:error, message} -> {:warn, message}
      warning -> warning
    end
  end

  defp json_transport(id, nil, %{"url" => _} = entry, dir) when not is_map_key(entry, "command"),
    do: json_transport(id, "http", entry, dir)

  defp json_transport(id, type, entry, dir) when type in [nil, "stdio"] do
    with {:ok, args} <- expand(id, Map.get(entry, "args", [])),
         {:ok, env} <- expand(id, Map.get(entry, "env", %{})),
         true <-
           (is_binary(entry["command"]) and is_list(args) and is_map(env)) ||
             {:warn, "#{id}: invalid stdio entry"},
         do:
           {:ok,
            {:stdio, %{command: entry["command"], args: args, env: env, cwd: Path.expand(dir)}}}
  end

  defp json_transport(id, "http", entry, _dir) do
    with {:ok, url} <- expand_value(id, entry["url"]),
         {:ok, headers} <- expand(id, Map.get(entry, "headers", %{})),
         true <- (value?(url) and is_map(headers)) || {:warn, "#{id}: invalid http entry"},
         {:ok, oauth} <- json_oauth(id, Map.get(entry, "oauth", %{})),
         do: {:ok, {:http, %{url: url, headers: headers, oauth: oauth}}}
  end

  defp json_transport(id, type, _entry, _dir) when is_binary(type),
    do: {:warn, "#{id}: unsupported transport type #{type}"}

  defp json_transport(id, type, _entry, _dir),
    do: {:warn, "#{id}: unsupported transport type #{inspect(type)}"}

  defp json_lifecycle(_id, "lazy"), do: {:ok, :lazy}
  defp json_lifecycle(_id, "keep_alive"), do: {:ok, :keep_alive}
  defp json_lifecycle(id, value), do: {:warn, "#{id}: invalid lifecycle #{inspect(value)}"}

  defp json_oauth(id, %{} = oauth) do
    with {:ok, client_id} <- optional_value(id, oauth["clientId"]),
         {:ok, client_secret} <- optional_value(id, oauth["clientSecret"]),
         do: {:ok, %{client_id: client_id, client_secret: client_secret}}
  end

  defp json_oauth(id, _oauth), do: {:warn, "#{id}: oauth must be an object"}

  defp optional_value(_id, nil), do: {:ok, nil}
  defp optional_value(id, value), do: expand_value(id, value)

  defp expand(id, list) when is_list(list), do: collect(list, &expand_value(id, &1))

  defp expand(id, %{} = map) do
    with {:ok, pairs} <- collect(map, &expand_pair(id, &1)), do: {:ok, Map.new(pairs)}
  end

  defp expand(id, value), do: expand_value(id, value)

  defp expand_pair(id, {key, value}) do
    with {:ok, v} <- expand_value(id, value), do: {:ok, {key, v}}
  end

  defp expand_value(id, value) when is_binary(value) do
    case Regex.run(@env_ref, value, capture: :all_but_first) do
      [name] ->
        {:ok, {:env, name}}

      [name, default] ->
        {:ok, {:env, name, default}}

      nil ->
        if value =~ "${", do: {:warn, "#{id}: ${...} must be the whole value"}, else: {:ok, value}
    end
  end

  defp expand_value(id, _value), do: {:warn, "#{id}: values must be strings"}

  defp collect(enum, fun) do
    Enum.reduce_while(enum, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        other -> {:halt, other}
      end
    end)
    |> then(fn result -> with {:ok, acc} <- result, do: {:ok, Enum.reverse(acc)} end)
  end

  # `a2a` and `a2a_` are reserved: their tool names would start with the
  # `a2a__` that permissions give A2A agents.
  defp check_id(id) do
    cond do
      not (id =~ @id and not String.contains?(id, "__")) -> {:warn, "#{id}: invalid server id"}
      String.starts_with?(id <> "__", "a2a__") -> {:warn, "#{id}: reserved server id"}
      true -> :ok
    end
  end

  defp value?(value) when is_binary(value), do: true
  defp value?({:env, name}), do: is_binary(name)
  defp value?({:env, name, default}), do: is_binary(name) and is_binary(default)
  defp value?(_value), do: false

  defp values?(list), do: is_list(list) and Enum.all?(list, &value?/1)

  defp value_map?(map),
    do: is_map(map) and Enum.all?(map, fn {k, v} -> is_binary(k) and value?(v) end)

  defp declaration(id, transport, opts) do
    declaration =
      opts
      |> Keyword.take(Keyword.keys(@defaults))
      |> Map.new()
      |> Map.merge(%{id: id, transport: transport})

    digest = :crypto.hash(:sha256, :erlang.term_to_binary(declaration, [:deterministic]))
    Map.put(declaration, :digest, Base.encode16(digest, case: :lower))
  end

  defp split(entries) do
    {for({:ok, d} <- entries, do: d), for({:warn, w} <- entries, do: w)}
  end

  defp merge({exs, exs_warnings}, {json, json_warnings}) do
    exs_ids = MapSet.new(exs, & &1.id)
    {shadowed, json} = Enum.split_with(json, &(&1.id in exs_ids))
    shadow_warnings = Enum.map(shadowed, &"#{&1.id}: .mcp.json entry shadowed by mcp.exs")
    unique = Enum.uniq_by(exs, & &1.id)
    duplicate_warnings = Enum.map(exs -- unique, &"#{&1.id}: duplicate server id in mcp.exs")

    %{
      declarations: unique ++ json,
      warnings: exs_warnings ++ duplicate_warnings ++ json_warnings ++ shadow_warnings
    }
  end
end
