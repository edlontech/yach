defmodule Yach.A2A.Directory do
  @moduledoc """
  The A2A agents visible to each scope, and a cache of their cards.

  `reload/2` reads `~/.yach/a2a.exs` and, once the project is trusted,
  `<project>/.yach/a2a.exs` (`Yach.A2A.Config`) in the caller, then replaces
  those scopes here. It keeps the cached cards of agents whose declaration did
  not change, so starting a session costs no refetch; `refresh: true` drops
  them all. Scope keys are those of
  `Yach.ProjectTrust`; a project agent shadows a global one with the same id.

  `fetch/3` fetches a missing card in the caller, never in this process, so a
  slow agent never blocks it; a card is cached only while its declaration is
  unchanged, and a failed fetch is remembered as the agent's error rather
  than cached. A restarted directory starts empty until the next reload, like
  `Yach.MCP.Catalog`.

  Each scope with at least one agent registers the `a2a` tool
  (`Yach.Tools.A2A`) under owner `"a2a"` in `Yach.Tool.Registry`; the entry
  lives as long as this process.
  """
  use GenServer

  alias Yach.A2A.Client
  alias Yach.A2A.Config
  alias Yach.MCP.OAuth, as: MCPOAuth
  alias Yach.ProjectTrust
  alias Yach.Tool.Entry

  @global "global"

  @type agent :: %{
          id: String.t(),
          scope: :global | :project,
          declaration: Config.declaration(),
          card: map() | nil,
          error: String.t() | nil,
          auth: nil | :signed_in | :signed_out
        }

  @doc "Starts the directory, registered under its module name."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Reloads the global and, when trusted, the project agents for `cwd`.
  `refresh: true` also drops their cached cards.
  """
  @spec reload(Path.t(), keyword()) :: :ok | {:error, term()}
  def reload(cwd, opts \\ []) do
    with home when is_binary(home) <- call(:home, {:error, :directory_unavailable}) do
      project =
        if ProjectTrust.trusted?(cwd),
          do: {:project, load(cwd)},
          else: :untrusted

      refresh? = Keyword.get(opts, :refresh, false)

      call(
        {:apply, ProjectTrust.scope_key(cwd), load(home), project, refresh?},
        {:error, :directory_unavailable}
      )
    end
  end

  @doc "The agents visible from `scope_keys`, project agents first."
  @spec agents([String.t()]) :: [agent()]
  def agents(scope_keys), do: {:agents, scope_keys} |> call([]) |> Enum.map(&auth/1)

  # Whether an agent whose card asks for OAuth is signed in; nil otherwise.
  defp auth(%{card: %{} = card, declaration: declaration} = agent) do
    case Client.target(declaration, card) do
      {:ok, %{oauth_resource: resource}} when is_binary(resource) ->
        %{
          agent
          | auth: if(MCPOAuth.signed_in?(resource), do: :signed_in, else: :signed_out)
        }

      _other ->
        agent
    end
  end

  defp auth(agent), do: agent

  @doc """
  The declaration and card of agent `id` visible from `scope_keys`, fetching
  the card when it is not cached. Takes `deadline_ms:` for the fetch.
  """
  @spec fetch([String.t()], String.t(), keyword()) ::
          {:ok, Config.declaration(), map()} | {:error, String.t()}
  def fetch(scope_keys, id, opts) do
    case call({:lookup, scope_keys, id}, :error) do
      {:ok, origin, declaration, card} ->
        if card, do: {:ok, declaration, card}, else: discover(origin, declaration, opts)

      :error ->
        {:error, "unknown agent #{id}"}
    end
  end

  @doc """
  The agents visible from `scope_keys` after fetching, concurrently and until
  `deadline_ms`, every card not cached yet.
  """
  @spec load_cards([String.t()], integer()) :: [agent()]
  def load_cards(scope_keys, deadline_ms) do
    {:agents, scope_keys}
    |> call([])
    |> Enum.filter(&is_nil(&1.card))
    |> Task.async_stream(&fetch(scope_keys, &1.id, deadline_ms: deadline_ms),
      timeout: :infinity,
      ordered: false
    )
    |> Stream.run()

    agents(scope_keys)
  end

  @doc """
  One line for an agent: its card's name and skill count and whether it needs
  a sign-in, or why it has no card.
  """
  @spec line(agent()) :: String.t()
  def line(%{id: id, scope: scope, card: %{} = card} = agent) do
    head = "#{id} (#{scope}): #{card["name"]}, #{length(List.wrap(card["skills"]))} skills"
    if agent.auth == :signed_out, do: head <> ", needs sign-in (run /a2a login #{id})", else: head
  end

  def line(%{id: id, scope: scope, error: error}),
    do: "#{id} (#{scope}): #{error || "card not loaded"}"

  @doc """
  The confirmation policy of a call named `a2a__<id>` from `cwd`: `:pass` for
  an agent with `confirm: :none`, `:confirm` otherwise, including unknown
  agents and when the directory is down; `:not_a2a` for any other name.
  """
  @spec policy(Path.t(), String.t()) :: :pass | :confirm | :not_a2a
  def policy(cwd, "a2a__" <> id) do
    case call({:lookup, ProjectTrust.scope_keys(cwd), id}, :error) do
      {:ok, _origin, %{confirm: :none}, _card} -> :pass
      _other -> :confirm
    end
  end

  def policy(_cwd, _name), do: :not_a2a

  @doc "The config warnings and errors of the scopes visible from `scope_keys`."
  @spec config_warnings([String.t()]) :: [String.t()]
  def config_warnings(scope_keys), do: call({:warnings, scope_keys}, [])

  defp load(dir) do
    case Config.load(dir, []) do
      {:ok, report} -> report
      {:error, message} -> %{declarations: [], warnings: [message]}
    end
  end

  defp discover(origin, declaration, opts) do
    result = Client.discover(declaration, opts)
    call({:card, origin, declaration, result}, :ok)

    with {:ok, card} <- result, do: {:ok, declaration, card}
  end

  defp call(message, fallback) do
    GenServer.call(__MODULE__, message)
  catch
    :exit, _reason -> fallback
  end

  ## Server

  @impl true
  def init(opts) do
    home =
      Keyword.get(opts, :home) || Application.get_env(:yach, :plugins_home) ||
        System.user_home!()

    {:ok, %{home: home, scopes: %{}, cards: %{}}}
  end

  @impl true
  def handle_call(:home, _from, state), do: {:reply, state.home, state}

  def handle_call({:apply, project_key, global, project, refresh?}, _from, state) do
    scopes = Map.put(state.scopes, @global, scope(global, :global))

    scopes =
      case project do
        {:project, report} -> Map.put(scopes, project_key, scope(report, :project))
        :untrusted -> Map.delete(scopes, project_key)
      end

    reloaded = [@global, project_key]

    cards =
      Map.reject(state.cards, fn {{key, _id}, {declaration, _result}} ->
        key in reloaded and
          (refresh? or declaration not in List.wrap(scopes[key][:declarations]))
      end)

    Enum.each(reloaded, &sync_tool(scopes, &1))
    {:reply, :ok, %{state | scopes: scopes, cards: cards}}
  end

  def handle_call({:agents, scope_keys}, _from, state) do
    agents =
      for {key, declaration} <- visible(state, scope_keys) do
        {card, error} =
          case Map.get(state.cards, {key, declaration.id}) do
            {^declaration, {:ok, card}} -> {card, nil}
            {^declaration, {:error, message}} -> {nil, message}
            _none -> {nil, nil}
          end

        %{
          id: declaration.id,
          scope: state.scopes[key].scope,
          declaration: declaration,
          card: card,
          error: error,
          auth: nil
        }
      end

    {:reply, agents, state}
  end

  # The origin `{scope_key, load}` names the load the declaration came from.
  def handle_call({:lookup, scope_keys, id}, _from, state) do
    reply =
      case Enum.find(visible(state, scope_keys), fn {_key, decl} -> decl.id == id end) do
        {key, declaration} ->
          card =
            case Map.get(state.cards, {key, id}) do
              {^declaration, {:ok, card}} -> card
              _other -> nil
            end

          {:ok, {key, state.scopes[key].load}, declaration, card}

        nil ->
          :error
      end

    {:reply, reply, state}
  end

  # Stored only if the scope has not been reloaded since the lookup, so a
  # fetch that spans a reload never brings back a dropped card.
  def handle_call({:card, {key, load}, declaration, result}, _from, state) do
    state =
      case state.scopes[key] do
        %{load: ^load} -> put_in(state.cards[{key, declaration.id}], {declaration, result})
        _reloaded -> state
      end

    {:reply, :ok, state}
  end

  def handle_call({:warnings, scope_keys}, _from, state) do
    warnings =
      for key <- ordered(scope_keys),
          scope = state.scopes[key],
          scope != nil,
          warning <- scope.warnings,
          do: warning

    {:reply, warnings, state}
  end

  defp scope(report, scope), do: Map.merge(report, %{scope: scope, load: make_ref()})

  defp sync_tool(scopes, key) do
    case scopes[key] do
      %{declarations: [_ | _]} ->
        Yach.Tool.Registry.register_scoped(Entry.from_module(Yach.Tools.A2A), key, "a2a")

      _none ->
        Registry.unregister(Yach.Tool.Registry, {key, "a2a", "a2a"})
    end
  end

  # `{scope_key, declaration}` pairs, project scopes first, ids unique.
  defp visible(state, scope_keys) do
    scope_keys
    |> ordered()
    |> Enum.flat_map(fn key ->
      case state.scopes[key] do
        nil -> []
        scope -> Enum.map(scope.declarations, &{key, &1})
      end
    end)
    |> Enum.uniq_by(fn {_key, declaration} -> declaration.id end)
  end

  defp ordered(scope_keys), do: Enum.sort_by(scope_keys, &(&1 == @global))
end
