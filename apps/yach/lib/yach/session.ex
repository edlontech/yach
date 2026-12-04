defmodule Yach.Session do
  @moduledoc "Client-facing operations on a supervised session."
  alias Yach.Error.Command.UnknownCommand
  alias Yach.Error.Invalid.NothingToCompact
  alias Yach.Error.Invalid.SessionBusy
  alias Yach.Error.Invalid.SessionNotFound
  alias Yach.Session.PubSub
  alias Yach.Session.Registry

  @efforts [:none, :minimal, :low, :medium, :high, :xhigh]

  @typedoc "Reasoning effort sent with turn requests; `nil` leaves the provider default."
  @type reasoning_effort :: :none | :minimal | :low | :medium | :high | :xhigh

  @doc "The reasoning effort levels, lowest first."
  @spec reasoning_efforts() :: [reasoning_effort()]
  def reasoning_efforts, do: @efforts

  @doc "Parses a stored effort name without interning atoms; anything else is `nil`."
  @spec parse_effort(String.t() | nil) :: reasoning_effort() | nil
  def parse_effort(text), do: Enum.find(@efforts, &(Atom.to_string(&1) == text))

  @doc "Subscribes the caller to events for session `id`, returning `:ok`."
  @spec subscribe(String.t()) :: :ok
  def subscribe(id), do: PubSub.subscribe(id)

  @doc "Unsubscribes the caller from events for session `id`, returning `:ok`."
  @spec unsubscribe(String.t()) :: :ok
  def unsubscribe(id), do: PubSub.unsubscribe(id)

  @doc """
  Starts a turn when idle, or queues the prompt while a turn runs.

  Returns `{:queued, prompt_id}` when queued and `SessionBusy` only when the
  queue already holds 8 prompts. Queued prompts start in order as turns finish.
  """
  @spec prompt(String.t(), String.t()) ::
          :ok | {:queued, String.t()} | {:error, SessionBusy.t() | SessionNotFound.t()}
  def prompt(id, text), do: call(id, {:prompt, text})

  @doc """
  Summarizes older history while idle, optionally guided by `instructions`.

  Returns immediately; the outcome arrives as compaction events.
  """
  @spec compact(String.t(), String.t() | nil) ::
          :ok | {:error, SessionBusy.t() | NothingToCompact.t() | SessionNotFound.t()}
  def compact(id, instructions), do: call(id, {:compact, instructions})

  @doc """
  Runs the slash command registered as `name` with the raw `args` string.

  Returns as soon as the command is accepted; it runs in its own supervised
  process under the session's command timeout, in any session state. Its
  outcome arrives as a `:command_finished` event, and anything it shows the
  user arrives as `:ui_notify`, `:ui_widget` or `:ui_segment` events.
  """
  @spec command(String.t(), String.t(), String.t()) ::
          :ok | {:error, UnknownCommand.t() | SessionNotFound.t()}
  def command(id, name, args), do: call(id, {:command, name, args})

  @doc "Removes a queued prompt before it starts. Unknown ids are ignored."
  @spec dequeue(String.t(), String.t()) :: :ok | {:error, SessionNotFound.t()}
  def dequeue(id, prompt_id), do: call(id, {:dequeue, prompt_id})

  @doc "Lists the session's background jobs, oldest first, with their output."
  @spec jobs(String.t()) :: [Yach.Session.Jobs.job()] | {:error, SessionNotFound.t()}
  def jobs(id), do: call(id, :jobs)

  @doc """
  Kills a running background job. The model is told with its next turn, as
  a `[job <id> finished: killed]` notice.
  """
  @spec kill_job(String.t(), String.t()) ::
          :ok | {:error, :unknown | :finished | SessionNotFound.t()}
  def kill_job(id, job_id), do: call(id, {:kill_job, job_id})

  @doc "Lists queued prompts, oldest first."
  @spec queue(String.t()) ::
          [%{prompt_id: String.t(), text: String.t()}] | {:error, SessionNotFound.t()}
  def queue(id), do: call(id, :queue)

  @doc """
  Switches the session to `model` (a `"provider:id"` spec) and persists it.

  Takes effect on the next model request, so a switch during a turn applies
  to the remaining steps of that turn.
  """
  @spec set_model(String.t(), String.t()) ::
          :ok | {:error, SessionNotFound.t() | Ecto.Changeset.t()}
  def set_model(id, model), do: call(id, {:set_model, model})

  @doc "Persists the permission mode, applied from the next tool batch."
  @spec set_mode(String.t(), Yach.Permissions.Mode.t()) :: :ok | {:error, term()}
  def set_mode(id, mode), do: call(id, {:set_mode, mode})

  @doc """
  Persists the reasoning effort, or clears it with `nil`. Takes effect on the
  next model request; non-reasoning models ignore it.
  """
  @spec set_effort(String.t(), reasoning_effort() | nil) :: :ok | {:error, term()}
  def set_effort(id, effort) when effort in [nil | @efforts], do: call(id, {:set_effort, effort})
  def set_effort(_id, effort), do: {:error, {:invalid_effort, effort}}

  @doc """
  Arms `skill` (loaded with `Yach.Skills.load/1`) for the next prompt that
  starts a turn. Arming the same name again replaces it; different names
  accumulate in order. Armed skills live only in memory.
  """
  @spec use_skill(String.t(), Yach.Skill.t()) :: :ok | {:error, SessionNotFound.t()}
  def use_skill(id, %Yach.Skill{body: body} = skill) when is_binary(body),
    do: call(id, {:use_skill, skill})

  @doc """
  Registers the calling process as a client that can answer UI requests.

  Requests go to the oldest attached client. The server monitors the caller
  and closes its open requests when it exits.
  """
  @spec attach_client(String.t()) :: {:ok, String.t()} | {:error, SessionNotFound.t()}
  def attach_client(id), do: call(id, :attach_client)

  @doc "Detaches the calling client and cancels its open UI requests, returning `:ok` or a session-not-found error."
  @spec detach_client(String.t()) :: :ok | {:error, SessionNotFound.t()}
  def detach_client(id), do: call(id, :detach_client)

  @doc """
  Answers a `:ui_request` addressed to the calling client. `result` is
  `{:ok, boolean}` for a confirm, `{:ok, text}` for an input, `{:ok, labels}`
  for a select, or `{:error, :cancelled}`.
  """
  @spec ui_reply(
          String.t(),
          reference(),
          {:ok, boolean() | String.t() | [String.t()]} | {:error, :cancelled}
        ) ::
          :ok | {:error, :unknown_request | SessionNotFound.t()}
  def ui_reply(id, request_id, result), do: call(id, {:ui_reply, request_id, result})

  @doc "Cancels the current turn or compaction and descendant turns, returning `:ok` or a session-not-found error."
  @spec cancel(String.t()) :: :ok | {:error, SessionNotFound.t()}
  def cancel(id), do: call(id, :cancel)

  @doc "Returns the session's current message history, oldest first, or a session-not-found error."
  @spec history(String.t()) :: [Yach.Store.Message.t()] | {:error, SessionNotFound.t()}
  def history(id), do: call(id, :history)

  @doc "Returns the session state atom or a session-not-found error."
  @spec status(String.t()) :: atom() | {:error, SessionNotFound.t()}
  def status(id), do: call(id, :status)

  @doc "Returns session identity, team membership, model, working directory and permission and reasoning settings, or a session-not-found error."
  @spec info(String.t()) ::
          %{
            id: String.t(),
            root_session_id: String.t(),
            team_id: String.t(),
            parent_session_id: String.t() | nil,
            handle: String.t() | nil,
            model: String.t(),
            cwd: Path.t()
          }
          | {:error, SessionNotFound.t()}
  def info(id), do: call(id, :info)

  @doc "The status-line segments set through `Yach.UI.segment/4`, by source and key."
  @spec segments(String.t()) ::
          %{{String.t(), String.t()} => Yach.UI.segment()} | {:error, SessionNotFound.t()}
  def segments(id), do: call(id, :segments)

  @doc "The widgets shown above the status line, by source and key."
  @spec widgets(String.t()) ::
          %{{String.t(), String.t()} => [String.t() | map()]} | {:error, SessionNotFound.t()}
  def widgets(id), do: call(id, :widgets)

  @doc "The panels active in root session `id`, in strip order; `[]` for a teammate."
  @spec panels(String.t()) :: [Yach.Panel.t()] | {:error, SessionNotFound.t()}
  def panels(id), do: call(id, :panels)

  @doc "Activates the structure called `name` in root session `id` on the operator's behalf."
  @spec activate_panel(String.t(), String.t()) ::
          {:ok, String.t()} | {:error, String.t() | SessionNotFound.t()}
  def activate_panel(id, name), do: call(id, {:activate_panel, name})

  @doc "Deactivates panel `name` in root session `id`."
  @spec deactivate_panel(String.t(), String.t()) ::
          {:ok, String.t()} | {:error, String.t() | SessionNotFound.t()}
  def deactivate_panel(id, name), do: call(id, {:deactivate_panel, name})

  @doc """
  Runs `action` of active panel `panel` in root session `id` on the
  operator's behalf, asking for approval the first time. Returns `:ok` once
  the run starts or the approval dialog is requested; results arrive as
  widget updates.
  """
  @spec run_panel_action(String.t(), String.t(), String.t()) ::
          :ok | {:error, String.t() | SessionNotFound.t()}
  def run_panel_action(id, panel, action), do: call(id, {:run_panel_action, panel, action})

  @doc """
  The last Git or Jujutsu snapshot read for the session's working copy, or
  `nil` before the first poll finishes. Refreshed while a client is attached
  and when a turn ends; also broadcast as a `:vcs_changed` event.
  """
  @spec vcs(String.t()) :: Yach.VCS.t() | nil | {:error, SessionNotFound.t()}
  def vcs(id), do: call(id, :vcs)

  defp call(id, request) do
    case Registry.whereis({:server, id}) do
      nil -> {:error, %SessionNotFound{session_id: id}}
      pid -> GenStateMachine.call(pid, request)
    end
  end
end
