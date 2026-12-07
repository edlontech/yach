defmodule Yach.A2A.Config do
  @moduledoc """
  Loads one scope directory's A2A agent declarations from
  `<dir>/.yach/a2a.exs`, trusted Elixir returning
  `%{agents: [id: [url: ..., ...]]}`.

  A file that does not return that shape, raises or times out is an error for
  the whole call. A bad entry (invalid id, missing `url`, invalid option) is
  skipped with a warning; unknown option keys are dropped with a warning; a
  repeated id keeps the first entry. Warnings never include option values,
  which may hold credentials.

  `url` is the agent's origin, whose card is read from
  `/.well-known/agent-card.json`, or the full URL of a card ending in `.json`.
  Header, url and oauth values stay literals or `{:env, name}` references, as
  in `Yach.MCP.Config`, until `Yach.MCP.Config.resolve/1` reads them when a
  request is made.
  """

  alias Yach.MCP.Config, as: MCPConfig

  @type declaration :: %{
          id: String.t(),
          url: MCPConfig.value(),
          headers: %{String.t() => MCPConfig.value()},
          confirm: :send | :none,
          oauth: %{client_id: MCPConfig.value() | nil, client_secret: MCPConfig.value() | nil},
          cross_origin: boolean(),
          call_timeout: pos_integer()
        }
  @type report :: %{declarations: [declaration()], warnings: [String.t()]}

  @id ~r/\A[a-z0-9_-]+\z/
  @defaults [
    headers: %{},
    confirm: :send,
    oauth: [],
    cross_origin: false,
    call_timeout: 120_000
  ]

  @doc """
  Loads `<dir>/.yach/a2a.exs`; a missing file has no agents. Option
  `timeout:` bounds the evaluation, default 10 s.
  """
  @spec load(Path.t(), keyword()) :: {:ok, report()} | {:error, String.t()}
  def load(dir, opts) do
    path = Path.join([dir, ".yach", "a2a.exs"])

    with true <- File.regular?(path) || {:ok, %{declarations: [], warnings: []}},
         {:ok, value} <- MCPConfig.evaluate(path, Keyword.get(opts, :timeout, 10_000)),
         {:ok, agents} <- agents(value, path) do
      {:ok, report(agents)}
    end
  end

  defp agents(%{agents: agents} = config, path) when map_size(config) == 1 do
    if Keyword.keyword?(agents),
      do: {:ok, agents},
      else: {:error, "#{path}: agents must be a keyword list"}
  end

  defp agents(_value, path), do: {:error, "#{path}: a2a.exs must return %{agents: keyword}"}

  defp report(agents) do
    {declarations, warnings} =
      Enum.reduce(agents, {[], []}, fn {id, opts}, {declarations, warnings} ->
        id = Atom.to_string(id)

        case entry(id, opts) do
          {:ok, declaration, warning} ->
            add(declarations, [warning | warnings], declaration)

          {:ok, declaration} ->
            add(declarations, warnings, declaration)

          {:warn, warning} ->
            {declarations, [warning | warnings]}
        end
      end)

    %{declarations: Enum.reverse(declarations), warnings: Enum.reverse(warnings)}
  end

  defp add(declarations, warnings, %{id: id} = declaration) do
    if Enum.any?(declarations, &(&1.id == id)),
      do: {declarations, ["#{id}: duplicate agent id, the first one is used" | warnings]},
      else: {[declaration | declarations], warnings}
  end

  defp entry(id, opts) do
    with true <- Regex.match?(@id, id) || {:warn, "#{id}: invalid agent id"},
         true <- Keyword.keyword?(opts) || {:warn, "#{id}: entry must be a keyword list"} do
      {known, unknown} = Keyword.split(opts, [:url | Keyword.keys(@defaults)])
      ignored = if unknown == [], do: "", else: "; unknown keys #{keys(unknown)} ignored"

      case known_entry(id, known) do
        {:ok, declaration} when ignored == "" -> {:ok, declaration}
        {:ok, declaration} -> {:ok, declaration, "#{id}: #{String.trim_leading(ignored, "; ")}"}
        {:warn, warning} -> {:warn, warning <> ignored}
      end
    end
  end

  defp known_entry(id, known) do
    duplicates = Keyword.keys(known) -- Enum.uniq(Keyword.keys(known))
    opts = Keyword.merge(@defaults, known)

    with true <- duplicates == [] || {:warn, "#{id}: duplicate keys #{keys(duplicates)}"},
         true <- value?(opts[:url]) || {:warn, "#{id}: url is required and must be a string"},
         {:ok, oauth} <- oauth(id, opts[:oauth]),
         :ok <- check_options(id, opts) do
      {:ok, opts |> Map.new() |> Map.merge(%{id: id, oauth: oauth})}
    end
  end

  defp keys(pairs_or_keys),
    do:
      Enum.map_join(pairs_or_keys, ", ", fn
        {key, _} -> inspect(key)
        key -> inspect(key)
      end)

  defp oauth(id, oauth) do
    with true <- Keyword.keyword?(oauth) || {:warn, "#{id}: oauth must be a keyword list"},
         {:ok, oauth} <- Keyword.validate(oauth, client_id: nil, client_secret: nil),
         true <-
           Enum.all?(oauth, fn {_key, value} -> is_nil(value) or value?(value) end) ||
             {:warn, "#{id}: invalid oauth settings"} do
      {:ok, Map.new(oauth)}
    else
      {:error, unknown} -> {:warn, "#{id}: duplicate or unknown oauth keys #{keys(unknown)}"}
      warning -> warning
    end
  end

  defp check_options(id, opts) do
    Enum.find_value(opts, :ok, fn {key, value} ->
      unless valid?(key, value), do: {:warn, "#{id}: invalid #{key}"}
    end)
  end

  defp valid?(:headers, value),
    do:
      is_map(value) and not is_struct(value) and
        Enum.all?(value, fn {k, v} -> is_binary(k) and value?(v) end)

  defp valid?(:confirm, value), do: value in [:send, :none]
  defp valid?(:cross_origin, value), do: is_boolean(value)
  defp valid?(:call_timeout, value), do: is_integer(value) and value > 0
  defp valid?(_key, _value), do: true

  defp value?(value) when is_binary(value), do: true
  defp value?({:env, name}), do: is_binary(name)
  defp value?({:env, name, default}), do: is_binary(name) and is_binary(default)
  defp value?(_value), do: false
end
