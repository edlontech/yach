defmodule Yach.Session.Server do
  @moduledoc "Stateful session process that loads persisted history and repairs interrupted tools."
  use GenStateMachine, callback_mode: [:state_functions, :state_enter]

  alias Yach.Event
  alias Yach.Session.History
  alias Yach.Session.PubSub
  alias Yach.Session.Registry
  alias Yach.Store

  defmodule Data do
    @moduledoc false
    defstruct [
      :session,
      :history,
      :cwd,
      :model,
      :system_prompt,
      :tasks,
      :request_ref,
      :turn_id,
      :turn_started_at,
      :started_at,
      tool_timeout: 120_000,
      pending: %{}
    ]
  end

  def start_link(opts) do
    session = Keyword.fetch!(opts, :session)
    GenStateMachine.start_link(__MODULE__, opts, name: Registry.via({:server, session.id}))
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    {:ok, session} = opts |> Keyword.fetch!(:session) |> Map.fetch!(:id) |> Store.fetch_session()
    history = History.load(session.head_message_id)
    orphans = History.orphaned_tool_calls(history)

    data = %Data{
      session: session,
      history: history,
      cwd: session.cwd,
      model: session.model,
      system_prompt: session.system_prompt,
      tasks: Registry.whereis({:tasks, session.id}),
      tool_timeout: Keyword.get(Keyword.get(opts, :opts, []), :tool_timeout) || 120_000,
      started_at: System.monotonic_time()
    }

    data =
      Enum.reduce(orphans, data, fn call, acc ->
        result = Sycophant.Message.tool_result(call, "interrupted")
        persist(acc, %{result | metadata: Map.put(result.metadata, "status", "interrupted")})
      end)

    :telemetry.execute(
      [:yach, :session, :start],
      %{system_time: System.system_time()},
      %{
        session_id: session.id,
        model: session.model,
        recovered: history != [],
        repaired_orphans: length(orphans)
      }
    )

    {:ok, :idle, data}
  end

  @impl true
  def terminate(reason, _state, data) do
    :telemetry.execute(
      [:yach, :session, :stop],
      %{duration: System.monotonic_time() - data.started_at},
      %{session_id: data.session.id, reason: reason}
    )
  end

  def idle(:enter, _old_state, data), do: {:keep_state, data}
  def idle(event, content, data), do: handle_common(:idle, event, content, data)

  defp handle_common(state, {:call, from}, :status, data) do
    {:keep_state, data, [{:reply, from, state}]}
  end

  defp handle_common(_state, {:call, from}, :history, data) do
    {:keep_state, data, [{:reply, from, data.history}]}
  end

  defp handle_common(_state, :info, _message, data), do: {:keep_state, data}

  defp handle_common(_state, {:call, from}, _request, data) do
    {:keep_state, data, [{:reply, from, {:error, :unsupported}}]}
  end

  defp persist(data, message) do
    {:ok, row} =
      Store.insert_message(%{
        session_id: data.session.id,
        parent_id: List.last(data.history) && List.last(data.history).id,
        message: message
      })

    broadcast(data, :message, %{message: row})
    %{data | history: data.history ++ [row]}
  end

  defp broadcast(data, type, payload) do
    PubSub.broadcast(data.session.id, %Event{
      session_id: data.session.id,
      type: type,
      data: payload
    })
  end
end
