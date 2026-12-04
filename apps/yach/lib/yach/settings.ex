defmodule Yach.Settings do
  @moduledoc """
  User settings stored in `~/.yach/settings.exs`.

  The file holds only overrides, as a nested keyword list whose path is the
  dotted key:

      [compaction: [threshold: 0.7], tools: [timeout: "10m"], tui: [show_thinking: false]]

  It is parsed as data and never evaluated: anything but literals is an
  error. Entries with an unknown key or an invalid value are ignored (and
  reported by `load/0`) but kept in the file when `set/2` rewrites it.
  Rewriting does not keep comments.

  Durations are written as `"90s"`, `"5m"`, `"1h"`, `"500ms"` or a
  combination such as `"4m30s"`, and returned by `get/1` in milliseconds. Settings with a `nil`
  default are unset until written.

  Values are cached in `:persistent_term`. `load/0` re-reads the file; it
  runs at application start and whenever a client opens the settings view.

  Installed plugins add their own settings under `plugins.<id>.<key>`
  through `put_plugin_schema/1`. A value written for a plugin that is not
  installed stays in the file and is not reported.

  A `:secret` setting is kept in the OS keychain (`HushOsKeychain`) and never
  in the file. `put_secret/2` writes it, `reset/1` deletes it, `get/1`
  returns it and `list/0` only tells whether it is set.
  """

  require Logger

  @efforts Enum.map(Yach.Session.reasoning_efforts(), &Atom.to_string/1)

  # {key, type, default, doc}
  @schema [
    {"defaults.model", :model, nil,
     "model for new sessions; unset reuses the last session's model"},
    {"defaults.mode", {:enum, ~w(ask auto yolo)}, nil,
     "permission mode for new sessions; unset reuses the last session's mode"},
    {"defaults.effort", {:enum, @efforts}, nil,
     "reasoning effort for new sessions; unset reuses the last session's effort"},
    {"defaults.reviewer_model", :model, nil,
     "auto-mode reviewer model; unset uses the ChatGPT plan reviewer or the session model"},
    {"tools.timeout", :duration, :timer.minutes(5),
     "deadline of one tool call; applies to sessions started afterwards"},
    {"tools.output_max_lines", :pos_integer, 2000, "lines kept from a tool's output"},
    {"tools.output_max_bytes", :pos_integer, 50_000, "bytes kept from a tool's output"},
    {"tools.codemode", :boolean, false, "offer the codemode script tool"},
    {"tools.hide_secret_env", :boolean, false,
     "drop *KEY*, *SECRET* and *TOKEN* environment variables from shell commands"},
    {"jobs.timeout", :duration, :timer.minutes(30),
     "deadline of a background job; applies to sessions started afterwards"},
    {"model.retries", :non_neg_integer, 3,
     "retries of a model request after a transient provider error; 0 disables"},
    {"compaction.threshold", :fraction, 0.8,
     "compact when context reaches this share of the window"},
    {"compaction.tail_tokens", :non_neg_integer, 20_000,
     "recent tokens kept verbatim by compaction"},
    {"prompt_cache.keepalive_window", :duration_or_zero, :timer.minutes(15),
     "how long an idle session's cache is kept warm; 0s disables pings"},
    {"prompt_cache.keepalive_interval", :duration, :timer.seconds(270),
     "time between keepalive pings"},
    {"prompt_cache.retention.anthropic", {:enum, ~w(5m 1h none)}, nil,
     "Anthropic cache retention; any value turns keepalive off"},
    {"prompt_cache.retention.openai", {:enum, ~w(in-memory 24h)}, nil,
     "OpenAI cache retention; any value turns keepalive off"},
    {"team.depth", :pos_integer, 3, "how deep agents can spawn agents"},
    {"team.live", :pos_integer, 8, "agents alive at once per team"},
    {"team.generating", :pos_integer, 4, "agents generating at once per team"},
    {"team.max_hops", :pos_integer, 6, "hops a message chain between agents may take"},
    {"team.sends_per_turn", :pos_integer, 5, "messages an agent may send per turn"},
    {"team.budget_warning", :fraction, 0.8, "warn agents at this share of their budget"},
    {"team.idle_timeout", :duration, :timer.minutes(5), "stop idle agents after this long"},
    {"tui.show_thinking", :boolean, true, "show reasoning blocks when the TUI starts"},
    {"tui.mouse_capture", :boolean, true, "capture the mouse for scrolling; applies on restart"},
    {"tui.collapsed_result_lines", :pos_integer, 5, "lines shown by a collapsed tool result"},
    {"tui.diff_panel", :boolean, true, "show the diff of uncommitted changes in a panel"},
    {"tui.diff_panel_position", {:enum, ~w(right left top bottom)}, "right",
     "side of the transcript the diff panel docks on"},
    {"tui.vim_mode", :boolean, false,
     "vim keys: normal and insert modes, Ctrl-w panes, yank and visual selection"}
  ]

  @cache {__MODULE__, :values}
  @raw {__MODULE__, :raw}
  @plugin_schema {__MODULE__, :plugin_schema}
  @secrets {__MODULE__, :secrets}

  @type type ::
          :boolean
          | :pos_integer
          | :non_neg_integer
          | :fraction
          | :duration
          | :duration_or_zero
          | :model
          | :string
          | :secret
          | {:enum, [String.t()]}
  @type schema_row :: {key :: String.t(), type(), default :: term(), doc :: String.t()}
  @type entry :: %{
          key: String.t(),
          type: type(),
          value: term(),
          default: term(),
          doc: String.t(),
          modified?: boolean()
        }

  @doc "The path of the settings file."
  @spec path() :: Path.t()
  def path do
    home = Application.get_env(:yach, :plugins_home) || System.user_home!()
    Path.join([home, ".yach", "settings.exs"])
  end

  @doc "The value of `key`, or its default when not set. Raises on an unknown key."
  @spec get(String.t()) :: term()
  def get(key) do
    case spec!(key) do
      {:secret, _default, _doc} -> secret(key)
      {_type, default, _doc} -> Map.get(values(), key, default)
    end
  end

  @doc """
  The value of every setting whose key starts with `prefix`, keyed by the
  rest of the key. Secrets are included.
  """
  @spec under(String.t()) :: %{String.t() => term()}
  def under(prefix) do
    values = values()

    for {key, type, default, _doc} <- schema(), String.starts_with?(key, prefix), into: %{} do
      value = if type == :secret, do: secret(key), else: Map.get(values, key, default)
      {String.replace_prefix(key, prefix, ""), value}
    end
  end

  @doc """
  Every setting, in schema order, plugin settings last. The value of a
  secret is `:set` or `nil`, never the secret.
  """
  @spec list() :: [entry()]
  def list do
    values = values()

    for {key, type, default, doc} <- schema() do
      values = if type == :secret and secret(key), do: %{key => :set}, else: values

      %{
        key: key,
        type: type,
        value: Map.get(values, key, default),
        default: default,
        doc: doc,
        modified?: Map.has_key?(values, key)
      }
    end
  end

  @doc """
  Replaces the settings contributed by plugins. Values already in the file
  apply at once; nothing is read from disk.
  """
  @spec put_plugin_schema([schema_row()]) :: :ok
  def put_plugin_schema(rows) do
    if rows != :persistent_term.get(@plugin_schema, []) do
      :persistent_term.put(@plugin_schema, rows)
      :persistent_term.put(@secrets, %{})

      with raw when is_map(raw) <- :persistent_term.get(@raw, nil), do: cache(raw)
    end

    :ok
  end

  @doc """
  Re-reads the file into the cache. Returns the ignored entries as messages;
  when the whole file is unreadable no override applies.
  """
  @spec load() :: {:ok, [String.t()]} | {:error, String.t()}
  def load do
    case read() do
      {:ok, raw} ->
        apply_settings(raw)

      {:error, message} = error ->
        apply_settings(%{})
        Logger.warning("ignoring #{path()}: #{message}")
        error
    end
  end

  @doc """
  Parses `text` as a value of `key` and writes it. `"default"` removes the
  override. Refuses to touch a file it cannot read, so it never overwrites it.
  """
  @spec set(String.t(), String.t()) :: :ok | {:error, String.t()}
  def set(key, "default"), do: reset(key)

  def set(key, text) when is_binary(text) do
    with {:ok, {type, _default, _doc}} <- spec(key),
         {:ok, value} <- cast(type, String.trim(text)) do
      update(&Map.put(&1, key, dump(type, value)))
    end
  end

  @doc "Stores the secret `key` in the OS keychain."
  @spec put_secret(String.t(), String.t()) :: :ok | {:error, String.t()}
  def put_secret(key, value) when is_binary(value) do
    case spec(key) do
      {:ok, {:secret, _default, _doc}} ->
        keychain(key, HushOsKeychain.put(service(key), value), value)

      {:ok, _other} ->
        {:error, "#{key} is not a secret"}

      error ->
        error
    end
  end

  @doc "Removes the override of `key`; a secret is deleted from the keychain."
  @spec reset(String.t()) :: :ok | {:error, String.t()}
  def reset(key) do
    case spec(key) do
      {:ok, {:secret, _default, _doc}} -> keychain(key, HushOsKeychain.delete(service(key)), nil)
      {:ok, _spec} -> update(&Map.delete(&1, key))
      error -> error
    end
  end

  defp keychain(key, result, value) when result in [:ok, {:error, :not_found}] do
    :persistent_term.put(@secrets, Map.put(:persistent_term.get(@secrets, %{}), key, value))
  end

  defp keychain(key, {:error, reason}, _value),
    do: {:error, HushOsKeychain.format_error(reason, service(key))}

  defp service(key), do: "yach.setting.#{key}"

  # Read once and cached, `nil` included: the keychain is slow and may prompt.
  defp secret(key) do
    case :persistent_term.get(@secrets, %{}) do
      %{^key => value} ->
        value

      secrets ->
        value = fetch_secret(key)
        :persistent_term.put(@secrets, Map.put(secrets, key, value))
        value
    end
  end

  defp fetch_secret(key) do
    case HushOsKeychain.fetch(service(key)) do
      {:ok, value} ->
        value

      {:error, reason} when reason == :not_found or elem(reason, 0) == :unavailable ->
        nil

      {:error, reason} ->
        Logger.warning(HushOsKeychain.format_error(reason, service(key)))
        nil
    end
  end

  @doc """
  Moves a boolean or enum setting to its next value; an enum with no default
  passes through unset. Other types return an error.
  """
  @spec cycle(String.t()) :: :ok | {:error, String.t()}
  def cycle(key) do
    case spec(key) do
      {:ok, {:boolean, _default, _doc}} ->
        set(key, to_string(not get(key)))

      {:ok, {{:enum, values}, default, _doc}} ->
        ring = if is_nil(default), do: [nil | values], else: values
        index = Enum.find_index(ring, &(&1 == get(key))) || -1

        case Enum.at(ring, rem(index + 1, length(ring))) do
          nil -> reset(key)
          next -> set(key, next)
        end

      {:ok, _other} ->
        {:error, "#{key} is not a toggle"}

      error ->
        error
    end
  end

  @doc "Formats a value of `type` the way `set/2` accepts it; `nil` is `unset`."
  @spec format(type(), term()) :: String.t()
  def format(_type, nil), do: "unset"
  def format(:boolean, true), do: "on"
  def format(:boolean, false), do: "off"
  def format(type, ms) when type in [:duration, :duration_or_zero], do: duration(ms)
  def format(_type, value), do: to_string(value)

  @doc "A short description of the values `type` accepts."
  @spec expected(type()) :: String.t()
  def expected(:boolean), do: "on or off"
  def expected(:pos_integer), do: "a positive integer"
  def expected(:non_neg_integer), do: "0 or a positive integer"
  def expected(:fraction), do: "a number between 0 and 1, exclusive"
  def expected(:duration), do: "a duration such as 90s, 5m, 1h or 4m30s"
  def expected(:duration_or_zero), do: "0s or a duration such as 90s, 5m, 1h or 4m30s"
  def expected(:model), do: "a model spec such as anthropic:claude-sonnet-4-5"
  def expected(:string), do: "any text"
  def expected(:secret), do: "a value typed into the masked dialog of /settings or /plugins"
  def expected({:enum, values}), do: Enum.join(values, ", ")

  defp values do
    case :persistent_term.get(@cache, nil) do
      nil ->
        load()
        :persistent_term.get(@cache)

      values ->
        values
    end
  end

  defp update(fun) do
    with {:ok, raw} <- read() do
      raw = fun.(raw)
      write!(raw)
      with {:ok, _warnings} <- apply_settings(raw), do: :ok
    end
  end

  defp apply_settings(raw) do
    warnings = cache(raw)
    enabled? = get("tools.codemode")

    # Settings load before the tool registry starts. Tools.init/1 handles that first load.
    if Process.whereis(Yach.Tools) && Yach.Tools.codemode?() != enabled? do
      case Yach.Tools.set_codemode(enabled?) do
        :ok -> {:ok, warnings}
        {:error, reason} -> {:error, "could not apply tools.codemode: #{inspect(reason)}"}
      end
    else
      {:ok, warnings}
    end
  end

  # Keeps the file's contents next to the valid values, so plugin settings
  # registered later apply without another read. Returns the warnings.
  defp cache(raw) do
    {values, warnings} = validate(raw)
    :persistent_term.put(@raw, raw)
    :persistent_term.put(@cache, values)
    warnings
  end

  defp schema, do: @schema ++ :persistent_term.get(@plugin_schema, [])

  defp spec(key) do
    case List.keyfind(schema(), key, 0) do
      {^key, type, default, doc} -> {:ok, {type, default, doc}}
      nil -> {:error, "unknown setting #{key}"}
    end
  end

  defp spec!(key) do
    case spec(key) do
      {:ok, spec} -> spec
      {:error, message} -> raise ArgumentError, message
    end
  end

  defp read do
    case File.read(path()) do
      {:ok, text} -> parse(text)
      {:error, :enoent} -> {:ok, %{}}
      {:error, reason} -> {:error, :file.format_error(reason) |> to_string()}
    end
  end

  defp parse(text) do
    with {:ok, quoted} <- quoted(text),
         true <- Macro.quoted_literal?(quoted) || {:error, "only literal values are allowed"},
         {term, _binding} = Code.eval_quoted(quoted),
         true <- (term == [] or keyword?(term)) || {:error, "expected a keyword list"} do
      {:ok, flatten(term, nil, %{})}
    end
  end

  defp quoted(text) do
    case text |> String.trim() |> Code.string_to_quoted() do
      {:ok, {:__block__, _meta, []}} -> {:ok, []}
      {:ok, quoted} -> {:ok, Macro.prewalk(quoted, &negate/1)}
      {:error, {_meta, message, token}} -> {:error, "syntax error: #{inspect(message)}#{token}"}
    end
  end

  # A negative number parses as a call to unary minus.
  defp negate({:-, _meta, [number]}) when is_number(number), do: -number
  defp negate(quoted), do: quoted

  defp keyword?(term), do: is_list(term) and term != [] and Keyword.keyword?(term)

  defp flatten(keyword, prefix, acc) do
    Enum.reduce(keyword, acc, fn {name, value}, acc ->
      key = if prefix, do: "#{prefix}.#{name}", else: Atom.to_string(name)
      if keyword?(value), do: flatten(value, key, acc), else: Map.put(acc, key, value)
    end)
  end

  defp validate(raw) do
    Enum.reduce(raw, {%{}, []}, fn {key, term}, {values, warnings} ->
      with {:ok, {type, _default, _doc}} <- known(key),
           {:ok, value} <- cast(type, term) do
        {Map.put(values, key, value), warnings}
      else
        :skip -> {values, warnings}
        {:error, message} -> {values, ["#{key}: #{message}" | warnings]}
      end
    end)
    |> then(fn {values, warnings} -> {values, Enum.sort(warnings)} end)
  end

  # A plugin that is not installed, or not loaded yet, has no schema: its
  # values are left alone rather than reported.
  defp known("plugins." <> _ = key), do: with({:error, _unknown} <- spec(key), do: :skip)
  defp known(key), do: spec(key)

  defp write!(raw) do
    path = path()
    File.mkdir_p!(Path.dirname(path))

    text =
      raw
      |> Enum.sort()
      |> Enum.reduce(%{}, fn {key, value}, acc ->
        put_in(acc, Enum.map(String.split(key, "."), &Access.key(&1, %{})), value)
      end)
      |> nest()
      |> inspect(limit: :infinity, printable_limit: :infinity)
      |> Code.format_string!()

    tmp = path <> ".tmp"
    File.write!(tmp, [text, ?\n])
    File.rename!(tmp, path)
  end

  # `put_in/2` builds maps with string keys; the file wants keyword lists.
  defp nest(map) when is_map(map),
    do: for({key, value} <- Enum.sort(map), do: {String.to_atom(key), nest(value)})

  defp nest(value), do: value

  defp dump(type, ms) when type in [:duration, :duration_or_zero], do: duration(ms)
  defp dump(_type, value), do: value

  @doc "Parses `value`, as written in the file or typed by the user, into a value of `type`."
  @spec cast(type(), term()) :: {:ok, term()} | {:error, String.t()}
  def cast(type, value)
  def cast(:string, text) when is_binary(text), do: {:ok, text}
  def cast(:boolean, value) when is_boolean(value), do: {:ok, value}
  def cast(:boolean, text) when text in ["on", "true"], do: {:ok, true}
  def cast(:boolean, text) when text in ["off", "false"], do: {:ok, false}
  def cast(:pos_integer, value) when is_integer(value) and value > 0, do: {:ok, value}
  def cast(:non_neg_integer, value) when is_integer(value) and value >= 0, do: {:ok, value}
  def cast(:fraction, value) when is_number(value) and value > 0 and value < 1, do: {:ok, value}

  def cast(type, text)
      when type in [:pos_integer, :non_neg_integer, :fraction] and is_binary(text) do
    parsed = if type == :fraction, do: Float.parse(text), else: Integer.parse(text)

    case parsed do
      {number, ""} -> cast(type, number)
      _ -> invalid(type)
    end
  end

  def cast(type, text) when type in [:duration, :duration_or_zero] and is_binary(text) do
    case Regex.run(~r/^(?:(\d+)h)?(?:(\d+)m)?(?:(\d+)s)?(?:(\d+)ms)?$/, text) do
      [match | parts] when match != "" ->
        [h, m, s, ms] =
          parts |> Enum.concat(["", "", "", ""]) |> Enum.take(4) |> Enum.map(&to_int/1)

        ms = :timer.hours(h) + :timer.minutes(m) + :timer.seconds(s) + ms
        if ms > 0 or type == :duration_or_zero, do: {:ok, ms}, else: invalid(type)

      _ ->
        invalid(type)
    end
  end

  def cast(:model, text) when is_binary(text) do
    case String.split(text, ":", parts: 2) do
      [provider, id] when provider != "" and id != "" -> {:ok, text}
      _ -> invalid(:model)
    end
  end

  def cast({:enum, values}, text) when is_binary(text) do
    if text in values, do: {:ok, text}, else: invalid({:enum, values})
  end

  def cast(type, _value), do: invalid(type)

  defp invalid(type), do: {:error, "expected #{expected(type)}"}

  defp to_int(""), do: 0
  defp to_int(digits), do: String.to_integer(digits)

  defp duration(0), do: "0s"

  defp duration(ms) do
    seconds = div(ms, 1000)

    [
      {div(seconds, 3600), "h"},
      {rem(div(seconds, 60), 60), "m"},
      {rem(seconds, 60), "s"},
      {rem(ms, 1000), "ms"}
    ]
    |> Enum.reject(fn {n, _unit} -> n == 0 end)
    |> Enum.map_join(fn {n, unit} -> "#{n}#{unit}" end)
  end
end
