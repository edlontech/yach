defmodule Yach.UI do
  @moduledoc """
  User interface calls available to tools, commands and hooks, on the host or
  on a plugin node.

  Every call is a synchronous `GenServer.call` to `context.server`, except
  interactive requests, which target `context.ui_server` when present. The
  server publishes the matching event to attached
  clients before replying, so what a callback shows and its own completion
  arrive in order without any further protocol. The session server is a
  `gen_statem`, which accepts these calls as `{:call, from}` events.

  `confirm/3`, `input/3` and `select/4` wait for the oldest attached client
  to answer. A declined prompt is `{:ok, false}`; cancellation, timeout, no
  client and client loss are errors, never approval, input or a choice.
  Interactive events include `agent: context[:handle]`, or `nil` without a handle.

  `segment/4` sets a keyed piece of the client's status line, owned by the
  calling source so plugins never overwrite each other. When the line is too
  narrow, the lowest priority segments are dropped first; the core ones are
  the model (100), `thinking hidden` (60) and the session id (50), while the
  activity indicator and the notice are never dropped.

  `panel/3` shows and updates one of the calling plugin's panels, declared
  under `panels` in its manifest. Panels live on the team's root session, so
  the call targets `context.ui_server` when present.

  `open_url/2` asks attached clients to open an http(s) link in the user's
  browser; clients that cannot open one may ignore it.
  """

  @default_confirm_timeout 120_000
  @colors ~w(black red green yellow blue magenta cyan gray dark_gray light_red light_green
             light_yellow light_blue light_magenta light_cyan white)a

  @type context :: %{
          optional(:server) => pid(),
          optional(:ui_server) => pid(),
          optional(:handle) => String.t() | nil,
          optional(:source) => String.t(),
          optional(any()) => any()
        }

  @doc "Asks the user a yes/no question. Options: `timeout:` in ms (default 120 000)."
  @spec confirm(context(), String.t(), keyword()) ::
          {:ok, boolean()}
          | {:error, :timeout | :no_client | :client_lost | :cancelled | :no_session}
  def confirm(context, prompt, opts),
    do: request(:confirm, context, prompt, opts, %{agent: Map.get(context, :handle)})

  @doc "Asks the user for one line of text. Options: `timeout:` in ms (default 120 000)."
  @spec input(context(), String.t(), keyword()) ::
          {:ok, String.t()}
          | {:error, :timeout | :no_client | :client_lost | :cancelled | :no_session}
  def input(context, prompt, opts),
    do: request(:input, context, prompt, opts, %{agent: Map.get(context, :handle)})

  @type option :: %{
          required(:label) => String.t(),
          optional(:description) => String.t() | nil
        }

  @doc """
  Asks the user to pick from `options`, each a map with a non-empty `label`
  and an optional `description`. Options: `multi:` (default `false`) lets the
  user pick several; `timeout:` in ms (default 120 000).

  The reply lists the chosen labels in option order, or holds the one line
  the user typed when the client lets them answer freely instead.
  """
  @spec select(context(), String.t(), [option()], keyword()) ::
          {:ok, [String.t()]}
          | {:error, :timeout | :no_client | :client_lost | :cancelled | :no_session}
  def select(context, prompt, options, opts \\ []) do
    opts = Keyword.validate!(opts, multi: false, timeout: @default_confirm_timeout)
    multi = opts[:multi]

    unless is_list(options) and options != [] and Enum.all?(options, &option?/1),
      do: raise(ArgumentError, "select options must be a non-empty list of %{label: string}")

    unless is_boolean(multi), do: raise(ArgumentError, "select multi must be a boolean")

    options = for o <- options, do: %{label: o.label, description: Map.get(o, :description)}

    request(:select, context, prompt, opts, %{
      options: options,
      multi: multi,
      agent: Map.get(context, :handle)
    })
  end

  defp option?(%{label: label} = option) when is_binary(label) and label != "",
    do: is_nil(Map.get(option, :description)) or is_binary(option.description)

  defp option?(_other), do: false

  defp request(kind, %{server: server} = context, prompt, opts, extra)
       when is_pid(server) and is_binary(prompt) do
    timeout = Keyword.get(opts, :timeout, @default_confirm_timeout)

    if is_integer(timeout) and timeout >= 0 do
      message = {:ui, kind, source(context), prompt, timeout, extra}
      GenServer.call(Map.get(context, :ui_server, server), message, timeout + 1_000)
    else
      raise ArgumentError, "#{kind} timeout must be a non-negative integer"
    end
  catch
    :exit, _ -> {:error, :timeout}
  end

  defp request(_kind, _context, _prompt, _opts, _extra), do: {:error, :no_session}

  @doc "Shows `text` to the user as a transient notice in the transcript."
  @spec notify(context(), String.t()) :: :ok
  def notify(context, text), do: call(context, {:ui, :notify, text})

  @doc """
  Asks attached clients to open `url` in the user's browser. Only http and
  https URLs with a host are accepted; anything else is `{:error, :unsupported}`.
  """
  @spec open_url(context(), String.t()) :: :ok | {:error, :unsupported}
  def open_url(context, url) when is_binary(url), do: call(context, {:ui, :open_url, url})

  @type segment :: %{
          text: String.t(),
          color: atom() | nil,
          align: :left | :right,
          priority: integer()
        }

  @doc "The named colors a segment may use."
  @spec colors() :: [atom()]
  def colors, do: @colors

  @doc """
  Sets the status-line segment `key` for this source to `text`, or removes it
  with `nil`. Options: `color:` (one of `colors/0`, default none), `align:`
  (`:left`, the default, or `:right`) and `priority:` (integer, default 0).
  The host trims the text and caps it at 40 characters.
  """
  @spec segment(context(), String.t(), String.t() | nil, keyword()) :: :ok
  def segment(context, key, text, opts \\ [])

  def segment(context, key, nil, _opts) when is_binary(key),
    do: call(context, {:ui, :segment, source(context), key, nil})

  def segment(context, key, text, opts) when is_binary(key) and is_binary(text) do
    opts = Keyword.validate!(opts, color: nil, align: :left, priority: 0)
    color = opts[:color]
    align = opts[:align]
    priority = opts[:priority]

    unless is_nil(color) or color in @colors,
      do: raise(ArgumentError, "unknown segment color #{inspect(color)}")

    unless align in [:left, :right],
      do: raise(ArgumentError, "segment align must be :left or :right")

    unless is_integer(priority), do: raise(ArgumentError, "segment priority must be an integer")

    segment = %{text: text, color: color, align: align, priority: priority}
    call(context, {:ui, :segment, source(context), key, segment})
  end

  def segment(_context, key, text, _opts) do
    raise ArgumentError,
          "segment key must be a string and text a string or nil, got #{inspect(key)} and #{inspect(text)}"
  end

  @doc """
  Activates this plugin's panel `name` when it is not active yet and sets
  `values`, a map of field name to value in the shape the `panel` tool takes
  (string keys, `nil` clears a field, so `%{"state" => "ok"}`). An empty map
  only activates it; `nil` instead of a map deactivates it.

  Setting values needs the panel's `writers` to be `:plugin` or `:both`.
  Errors name the problem, for example an unknown field or a bad value.
  """
  @spec panel(context(), String.t(), map() | nil) :: :ok | {:error, String.t()}
  def panel(context, name, values) when is_binary(name) and (is_map(values) or is_nil(values)) do
    context = Map.put(context, :server, Map.get(context, :ui_server) || Map.get(context, :server))

    case call(context, {:ui, :panel, source(context), name, values}) do
      {:ok, _description} -> :ok
      reply -> reply
    end
  end

  defp call(%{server: server}, message) when is_pid(server) do
    GenServer.call(server, message)
  catch
    :exit, _ -> :ok
  end

  defp call(_context, _message), do: :ok

  defp source(context), do: Map.get(context, :source, "core")
end
