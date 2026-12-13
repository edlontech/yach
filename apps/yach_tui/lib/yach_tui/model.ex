defmodule YachTui.Model do
  @moduledoc """
  All TUI state and its transitions, as pure functions.

  Transitions return effects (`t:effect/0`) instead of performing them.
  `YachTui.App` runs each effect against `Yach.Session` or `Yach.Sessions`
  and feeds the outcome back through `effect_result/3`. The only mutable
  thing touched here is the `Textarea` NIF reference.

  Status is set only from `:status_changed` events and from attach; it is
  never inferred from other events. Each change to a busy status restarts the
  elapsed clock, so the status line times the current activity rather than the
  whole turn.

  While a dialog request is current (a confirm addressed to this client or
  the local project trust prompt) it takes every key except Ctrl-C; session
  events keep updating the transcript behind it. A `:select` request (the
  ask tool) is drawn inline below the input box by `YachTui.Question`; every
  other request is a popup.

  The client stays attached to `root_id`, the team's operator session, while
  `session_id` is the session being viewed (the root or a teammate). Asks
  are accepted from the root topic and answered to the root; every other
  event is applied only from the viewed session. `{:view, id}` swaps the
  viewed session without touching the root attachment, and Ctrl-B returns to
  the root. `/agents` and Ctrl-O open the team picker, where Enter views a
  member (resuming it first when stopped) and Ctrl-X stops one.

  `/agents-view` opens `agents_view`, a full-screen `YachTui.AgentsView`
  grid with one tile per live teammate (the root excluded). Events from tile
  sessions update their tile and still reach the viewed session as usual.
  Each change to the root's team widget refreshes the tiles from the roster;
  the grid closes when no agent is live. Tab and Shift-Tab move between
  tiles, Enter prompts the focused tile's agent, PageUp/PageDown scroll its
  transcript and Esc closes the grid. While it is open it takes every key
  but Ctrl-C and dialog answers.

  `running_agents` is the number of lines in the root's `core`/`agents`
  widget, which has one line per live (not stopped) member; only lines are
  counted, never their text, and the team re-pushes the widget when the root
  restarts. It follows the root whichever session is viewed. Switching away
  while it is positive (`/new`, `/resume`, `/fork`) keeps the count in
  `left_running` until the attach that follows, which writes a transcript
  line warning that their questions will fail; the switch is never blocked.

  In the input, Up on the first row and Down on the last row browse earlier
  submissions (`YachTui.InputHistory`), seeded on attach from the viewed
  session's persisted prompts; elsewhere they move the cursor, and
  the command menu takes them while it is open. Ctrl-G opens the input in the
  user's editor (`{:edit_input, text}`, run by `YachTui.Editor`) and puts the
  saved text back in the input. The editor draws over the screen, so `repaint`
  then renders one blank frame and the next frame is drawn in full;
  `mouse_capture` tells the editor whether to turn mouse reporting back on.

  `diff` is the working-copy diff of the root session's repository, loaded on
  attach and replaced by the root's `:vcs_changed` events whichever session is
  viewed. While it is not empty and `diff_side` is set (from the
  `tui.diff_panel` and `tui.diff_panel_position` settings), `panes/2` docks
  the diff panel on that side of the transcript; a terminal too small for
  both hides the panel. Tab moves from the transcript to the panel, where
  Up/Down/PageUp/PageDown scroll it.

  Dragging with the left button over the transcript selects text
  (`YachTui.Selection`); releasing it emits `{:copy, selection}` and clears
  the selection.

  With `tui.vim_mode` on, `vim` holds the mode (`nil` when off) and `pending`
  the keys of an unfinished sequence; `YachTui.Vim` maps the keys before the
  regular bindings see them. Insert mode only applies to the input. A visual
  selection reuses `selection` with a keyboard cursor. `register` keeps the
  last copied text for `p`, whether it came from the mouse, `yy` or visual
  mode.

  `dialogs` is left out of `inspect/1` because an API key dialog holds the
  typed secret.
  """

  alias ExRatatui.Event.Key
  alias ExRatatui.Event.Mouse
  alias ExRatatui.Layout.Rect
  alias Sycophant.Error.Invalid.OAuthFailed
  alias Yach.Error.Invalid.SessionBusy
  alias Yach.Error.Invalid.SessionNotFound
  alias Yach.Permissions.Mode
  alias YachTui.AgentsView
  alias YachTui.Commands
  alias YachTui.Completion
  alias YachTui.DiffView
  alias YachTui.InputHistory
  alias YachTui.Pastes
  alias YachTui.Picker
  alias YachTui.Selection
  alias YachTui.Transcript
  alias YachTui.Usage
  alias YachTui.UsageView
  alias YachTui.Vim

  @derive {Inspect, except: [:dialogs]}
  # All TUI state lives in one flat struct on purpose: transitions match it
  # directly, so grouping fields would add indirection without removing state.
  # credo:disable-for-next-line Credo.Check.Warning.StructFieldAmount
  defstruct session_id: nil,
            root_id: nil,
            handle: nil,
            running_agents: 0,
            left_running: 0,
            model_name: nil,
            permission_mode: :ask,
            reasoning_effort: nil,
            cwd: nil,
            status: :idle,
            turn_started_at: nil,
            elapsed: 0,
            timer: nil,
            transcript: %Transcript{},
            usage: %Usage{},
            queue: [],
            queue_selected: 0,
            textarea: nil,
            input_history: %InputHistory{},
            pastes: %{},
            focus: :input,
            picker: nil,
            usage_view: nil,
            agents_view: nil,
            notice: nil,
            client_id: nil,
            dialogs: [],
            widgets: %{},
            segments: %{},
            diff: [],
            diff_scroll: 0,
            diff_side: nil,
            selection: nil,
            vim: nil,
            pending: "",
            register: nil,
            commands: [],
            files: [],
            completion: nil,
            mouse_capture: false,
            repaint: false,
            width: 0,
            height: 0

  # Rows the mouse wheel moves the transcript. The scrollbar drags one row per
  # terminal row, so the wheel is coarser than a drag on purpose.
  @wheel_rows 3
  # The diff panel needs a transcript area at least this wide to dock on a
  # side, or this tall to dock above or below.
  @diff_min_width 80
  @diff_min_height 10

  @request_keys [:request_id, :kind, :prompt, :source]
  @select_keys @request_keys ++ [:options, :multi]
  # Pickers that keep their cursor and filter when reopened over themselves.
  @reopenable [:skills, :mcp, :agents, :jobs, :panels, :plugins, :settings]
  @visual [:visual, :visual_line]

  @type focus :: :input | :transcript | :diff | :queue | :picker | :usage_view | :agents_view
  @type side :: :right | :left | :top | :bottom
  @type vim :: nil | :insert | :normal | :visual | :visual_line
  @typedoc """
  A plain widget line, a core `agents` line with its `#rrggbb` color, or a
  core `panel:<name>` entry with the panel's title, typed fields and last
  writer (drawn as a block by `YachTui.PanelView`).
  """
  @type widget_line ::
          String.t()
          | %{handle: String.t(), color: String.t() | nil, text: String.t()}
          | %{title: String.t(), fields: [map()], updated_by: String.t() | nil}
  @type effect ::
          :attach
          | {:prompt, String.t()}
          | :cancel
          | :refresh_models
          | {:dequeue, String.t()}
          | {:open_picker,
             :sessions
             | {:project_sessions, Path.t()}
             | :models
             | :skills
             | :tools
             | :mcp
             | {:mcp_tools, String.t()}
             | :login
             | :logout
             | :agents
             | :jobs
             | {:job_output, String.t()}
             | :plugins
             | {:plugin, String.t()}
             | :settings}
          | {:set_setting, String.t(), String.t()}
          | {:set_secret, String.t(), String.t()}
          | {:cycle_setting, String.t()}
          | {:reset_setting, String.t()}
          | {:stop_agent, String.t()}
          | :agents_view
          | {:watch_agents, [map()]}
          | {:unwatch_agents, [String.t()]}
          | {:prompt_agent, String.t(), String.t()}
          | {:kill_job, String.t()}
          | {:activate_panel, String.t()}
          | {:deactivate_panel, String.t()}
          | {:run_panel_action, String.t(), String.t()}
          | {:delete_panel_structure, :global | :project, String.t()}
          | {:usage_report, Yach.Usage.period()}
          | {:mcp_server, String.t(), boolean()}
          | {:mcp_lifecycle, String.t(), :lazy | :keep_alive}
          | {:mcp_tool, String.t(), String.t(), boolean()}
          | {:skill, String.t(), boolean()}
          | {:set_model, String.t()}
          | {:set_mode, :ask | :auto | :yolo}
          | {:start, keyword()}
          | {:resume, String.t()}
          | {:resume_view, String.t()}
          | {:fork, String.t()}
          | {:switch, String.t()}
          | {:view, String.t()}
          | {:timer, :start | :stop}
          | {:command, String.t(), String.t()}
          | :load_commands
          | :load_files
          | {:ui_reply, reference(),
             {:ok, boolean() | String.t() | [String.t()]} | {:error, :cancelled}}
          | {:trust, Path.t()}
          | {:check_trust, Path.t()}
          | {:login, :start | :claude | {:complete, String.t()}}
          | :logout
          | {:logout, :claude}
          | {:save_api_key, map(), String.t()}
          | {:adopt_model, atom()}
          | {:delete_api_key, map()}
          | {:open_browser, String.t()}
          | {:alert, String.t(), String.t()}
          | {:copy, Selection.t() | String.t()}
          | {:edit_input, String.t()}
  @typedoc """
  A modal request waiting for an answer. Confirm, input and select requests
  come from `:ui_request` events addressed to this client; an input request
  keeps the typed text in `input`. A select request keeps the highlighted row
  in `selected` (index `length(options)` is the free-text row) and the toggled
  rows in `checked`; once the user picks the free-text row it gains `input`
  and behaves as an input request. The trust prompt is a local request with
  id `:trust`; the API key prompt opened from `/login` is a local input
  request with id `:api_key` that keeps the chosen `provider`, and the prompt
  for a secret setting one with id `:secret` that keeps the `setting` key.
  Panel deletion is a local confirm whose id carries the scope and name.
  `dialogs` is first in, first out and only its head is shown.
  """
  @type request :: %{
          required(:request_id) =>
            reference()
            | :trust
            | :api_key
            | :secret
            | {:delete_panel_structure, :global | :project, String.t()},
          required(:kind) => :confirm | :trust | :input | :select | :api_key | :secret,
          required(:prompt) => String.t(),
          required(:source) => String.t(),
          optional(:input) => String.t(),
          optional(:options) => [%{label: String.t(), description: String.t() | nil}],
          optional(:multi) => boolean(),
          optional(:selected) => non_neg_integer(),
          optional(:checked) => MapSet.t(non_neg_integer()),
          optional(:provider) => map()
        }
  @type t :: %__MODULE__{
          session_id: String.t(),
          root_id: String.t(),
          handle: String.t() | nil,
          running_agents: non_neg_integer(),
          left_running: non_neg_integer(),
          model_name: String.t() | nil,
          permission_mode: :ask | :auto | :yolo,
          reasoning_effort: Yach.Session.reasoning_effort() | nil,
          cwd: Path.t() | nil,
          status: :idle | :generating | :running_tools | :compacting,
          turn_started_at: integer() | nil,
          elapsed: non_neg_integer(),
          timer: term(),
          transcript: Transcript.t(),
          usage: Usage.t(),
          queue: [%{prompt_id: String.t(), text: String.t()}],
          queue_selected: non_neg_integer(),
          textarea: reference(),
          input_history: InputHistory.t(),
          pastes: Pastes.t(),
          focus: focus(),
          picker: Picker.t() | nil,
          usage_view: UsageView.t() | nil,
          agents_view: AgentsView.t() | nil,
          notice: String.t() | nil,
          client_id: String.t() | nil,
          dialogs: [request()],
          widgets: %{{String.t(), String.t()} => [widget_line()]},
          segments: %{{String.t(), String.t()} => map()},
          diff: [Yach.VCS.file()],
          diff_scroll: non_neg_integer(),
          diff_side: side() | nil,
          selection: Selection.t() | nil,
          vim: vim(),
          pending: String.t(),
          register: String.t() | nil,
          commands: [Completion.item()],
          files: [String.t()],
          completion: Completion.t() | nil,
          mouse_capture: boolean(),
          repaint: boolean(),
          width: non_neg_integer(),
          height: non_neg_integer()
        }

  @doc """
  Builds the initial model; `opts` requires `:textarea` and accepts `:width`,
  `:height`, `:login`, which opens the `/login` picker right away,
  `:show_thinking` (default true), the initial reasoning visibility, and
  `:mouse_capture` (default false), whether the terminal reports the mouse.
  """
  @spec new(String.t(), keyword()) :: {t(), [effect()]}
  def new(session_id, opts) do
    model = %__MODULE__{
      session_id: session_id,
      root_id: session_id,
      textarea: Keyword.fetch!(opts, :textarea),
      transcript: %Transcript{reasoning?: Keyword.get(opts, :show_thinking, true)},
      diff_side: diff_side(),
      vim: if(opts[:vim], do: :insert),
      mouse_capture: Keyword.get(opts, :mouse_capture, false)
    }

    effects = if opts[:login], do: [:attach, {:open_picker, :login}], else: [:attach]
    {resize(model, Keyword.get(opts, :width, 0), Keyword.get(opts, :height, 0)), effects}
  end

  @doc """
  Applies a session event. `quiet?` tells whether this event ends a burst;
  deferred transcript measurement runs only then. While a teammate is
  viewed, the root's asks and their closings still apply and a root restart
  re-attaches; any other event from a session other than the viewed one (left
  in the mailbox after a switch or view) is ignored. The root's team widget
  updates `running_agents` and its VCS snapshot updates `diff` either way.
  """
  @spec apply_event(t(), Yach.Event.t(), boolean()) :: {t(), [effect()]}
  def apply_event(model, event, quiet? \\ true)

  def apply_event(
        %__MODULE__{root_id: root} = model,
        %Yach.Event{session_id: root, type: :ui_widget, data: %{source: "core", key: "agents"}} =
          e,
        quiet?
      ) do
    {model, effects} = route(%{model | running_agents: length(e.data.lines || [])}, e, quiet?)
    {model, effects ++ if(model.agents_view, do: [:agents_view], else: [])}
  end

  def apply_event(
        %__MODULE__{root_id: root} = model,
        %Yach.Event{session_id: root, type: :vcs_changed, data: %{vcs: vcs}},
        _quiet?
      ),
      do: {sync(%{model | diff: vcs.files}), []}

  def apply_event(%__MODULE__{agents_view: %AgentsView{} = view} = model, event, quiet?),
    do: route(%{model | agents_view: AgentsView.apply_event(view, event, quiet?)}, event, quiet?)

  def apply_event(model, event, quiet?), do: route(model, event, quiet?)

  defp route(%__MODULE__{root_id: root, session_id: id} = model, %Yach.Event{} = e, quiet?)
       when e.session_id == root and id != root do
    case e.type do
      type when type in [:ui_request, :ui_request_closed] -> apply_own(model, e, quiet?)
      :session_started -> {%{model | notice: "session recovered"}, [:attach]}
      _type -> {model, []}
    end
  end

  defp route(%__MODULE__{session_id: id} = model, %Yach.Event{session_id: other}, _quiet?)
       when other != id,
       do: {model, []}

  defp route(model, event, quiet?), do: apply_own(model, event, quiet?)

  defp apply_own(model, %Yach.Event{type: type, data: data}, quiet?) do
    {model, effects} = event(model, type, data)
    model = if quiet?, do: transcript(model, &Transcript.measure_dirty/1), else: model
    {sync(model), effects}
  end

  defp event(m, :turn_started, _data),
    do: {%{m | turn_started_at: now(), elapsed: 0}, start_timer(m)}

  defp event(m, :message, %{message: row}) do
    m = transcript(m, &Transcript.replace_open(&1, row))
    {%{m | usage: Usage.add(m.usage, row, m.model_name)}, []}
  end

  defp event(%__MODULE__{status: :idle} = m, delta, _data)
       when delta in [:text_delta, :reasoning_delta],
       do: {m, []}

  defp event(m, :text_delta, %{text: text}),
    do: {transcript(m, &Transcript.append_delta(&1, :assistant, text)), []}

  defp event(m, :reasoning_delta, %{text: text}),
    do: {transcript(m, &Transcript.append_delta(&1, :reasoning, text)), []}

  defp event(m, :tool_call_started, %{tool_call: call}),
    do: {transcript(m, &Transcript.tool_started(&1, call)), []}

  defp event(m, :tool_call_prepared, %{tool_call_id: id, arguments: arguments} = data),
    do: {transcript(m, &Transcript.tool_prepared(&1, id, data[:name], arguments)), []}

  defp event(m, :tool_call_finished, %{tool_call: call, result: result}),
    do: {transcript(m, &Transcript.tool_finished(&1, call, result)), []}

  defp event(m, :turn_finished, %{outcome: outcome}) do
    m = transcript(m, &Transcript.finalize_turn/1)

    m =
      case outcome do
        :cancelled ->
          transcript(m, &Transcript.notice(&1, "cancelled"))

        :error ->
          transcript(m, &Transcript.notice(&1, "turn failed"))

        _ ->
          m
      end

    {%{m | turn_started_at: nil}, stop_timer(m)}
  end

  defp event(m, :compaction_started, %{reason: :manual}),
    do: {%{m | turn_started_at: now(), elapsed: 0}, start_timer(m)}

  defp event(m, :compaction_finished, %{reason: reason, outcome: outcome}) do
    m =
      case outcome do
        {:error, error} ->
          transcript(m, &Transcript.notice(&1, "compaction failed: " <> message(error)))

        _ ->
          m
      end

    if reason == :manual, do: {%{m | turn_started_at: nil}, stop_timer(m)}, else: {m, []}
  end

  defp event(m, :error, %{error: error}),
    do: {transcript(m, &Transcript.error(&1, message(error))), []}

  defp event(m, :model_retry, %{error: error, attempt: attempt, max: max, delay: delay}) do
    text = "#{message(error)} · retrying #{attempt}/#{max} in #{ceil(delay / 1000)}s"
    {transcript(m, &(&1 |> Transcript.drop_open() |> Transcript.error(text))), []}
  end

  defp event(m, :status_changed, %{status: status}) do
    if status != :idle and status != m.status do
      {%{m | status: status, turn_started_at: now(), elapsed: 0}, []}
    else
      {%{m | status: status}, []}
    end
  end

  defp event(m, :prompt_queued, item), do: {add_queued(m, item), []}

  defp event(m, :prompt_dequeued, %{prompt_id: id}),
    do: {%{m | queue: Enum.reject(m.queue, &(&1.prompt_id == id))}, []}

  defp event(%__MODULE__{session_id: id, root_id: root} = m, :session_started, _data)
       when id != root,
       do: {%{m | notice: "session recovered"}, [{:view, id}]}

  defp event(m, :session_started, _data),
    do: {%{m | notice: "session recovered"}, [:attach]}

  defp event(m, :model_changed, %{model: model}), do: {set_model(m, model), []}
  defp event(m, :mode_changed, %{mode: mode}), do: {%{m | permission_mode: mode}, []}

  defp event(m, :effort_changed, %{effort: effort}),
    do: {%{m | reasoning_effort: effort}, []}

  defp event(m, :ui_notify, %{text: text}),
    do: {transcript(m, &Transcript.notice(&1, text)), []}

  defp event(m, :ui_open_url, %{url: url}), do: {m, [{:open_browser, url}]}

  defp event(%__MODULE__{client_id: id} = m, :ui_request, %{client_id: id} = request)
       when is_binary(id),
       do:
         {%{m | dialogs: m.dialogs ++ [dialog_request(request)]},
          [{:alert, "Yach", Map.get(request, :prompt, "")}]}

  defp event(m, :ui_request_closed, %{request_id: id}),
    do: {close_dialog(m, id), []}

  defp event(m, :ui_segment, %{source: source, key: key, segment: nil}),
    do: {%{m | segments: Map.delete(m.segments, {source, key})}, []}

  defp event(m, :ui_segment, %{source: source, key: key, segment: segment}),
    do: {%{m | segments: Map.put(m.segments, {source, key}, segment)}, []}

  defp event(m, :ui_widget, %{source: source, key: key, lines: nil}),
    do: {%{m | widgets: Map.delete(m.widgets, {source, key})}, []}

  defp event(m, :ui_widget, %{source: source, key: key, lines: lines}),
    do: {%{m | widgets: Map.put(m.widgets, {source, key}, lines)}, []}

  defp event(%__MODULE__{picker: %Picker{kind: :plugins}} = m, :plugins_changed, _data),
    do: {m, [{:open_picker, :plugins}]}

  defp event(
         %__MODULE__{picker: %Picker{kind: :plugin, plugin: %{id: id}}} = m,
         :plugins_changed,
         _data
       ),
       do: {m, [{:open_picker, {:plugin, id}}]}

  defp event(m, :skill_loaded, %{name: name, source: source}),
    do: {transcript(m, &Transcript.skill_loaded(&1, name, source)), []}

  defp event(m, :command_finished, %{name: name, result: {:error, error}}),
    do: {transcript(m, &Transcript.notice(&1, "/#{name} failed: #{message(error)}")), []}

  defp event(m, _type, _data), do: {m, []}

  @doc "Feeds back the outcome of an effect run by the App."
  @spec effect_result(t(), effect(), term()) :: {t(), [effect()]}
  def effect_result(model, effect, result) do
    {model, effects} = result(model, effect, result)
    {sync(model), effects}
  end

  defp result(m, :attach, %{info: info} = r) do
    viewed = Map.get(r, :session_id, m.session_id)

    m =
      if viewed == m.session_id, do: m, else: notice(m, "teammate unavailable, viewing the root")

    m = load(%{m | session_id: viewed, diff: diff_files(r[:vcs])}, r)
    m = %{m | client_id: r[:client_id], dialogs: []}
    clock(m |> ask_trust(r[:ask_trust?], info.cwd) |> warn_left())
  end

  defp result(m, :attach, {:error, error}), do: {notice(m, message(error)), []}

  defp result(m, {:view, id}, %{info: _} = r),
    do: clock(load(%{m | session_id: id, turn_started_at: nil, elapsed: 0}, r))

  defp result(m, {:view, _id}, {:error, error}), do: {notice(m, message(error)), []}

  defp result(m, {:trust, cwd}, :ok), do: {notice(m, "trusted #{cwd}"), []}
  defp result(m, {:trust, _cwd}, {:error, error}), do: {notice(m, message(error)), []}

  defp result(m, {:command, _name, _args}, {:error, error}), do: {notice(m, message(error)), []}

  defp result(%__MODULE__{cwd: cwd} = m, {:command, "plugins", "reload"}, :ok)
       when is_binary(cwd),
       do: {m, [{:check_trust, cwd}]}

  defp result(m, {:check_trust, cwd}, ask?),
    do: {ask_trust(m, ask?, cwd), []}

  defp result(m, :load_commands, pairs) when is_list(pairs),
    do: {%{m | commands: pairs, completion: Completion.match(pairs, input(m))}, []}

  defp result(m, :load_files, paths) when is_list(paths),
    do: {%{m | files: paths, completion: Completion.files(paths, before_cursor(m))}, []}

  defp result(m, {:prompt, text}, {:queued, id}),
    do: {add_queued(m, %{prompt_id: id, text: text}), []}

  defp result(m, {:prompt, text}, {:error, %SessionBusy{}}) do
    ExRatatui.textarea_set_value(m.textarea, text)
    {notice(m, "queue full"), []}
  end

  defp result(
         %__MODULE__{session_id: id, root_id: root} = m,
         {:prompt, _text},
         {:error, %SessionNotFound{}}
       )
       when id != root,
       do: {notice(m, "teammate stopped, resuming"), [{:resume_view, id}]}

  defp result(m, {:prompt, _text}, {:error, %SessionNotFound{}}),
    do: {notice(m, "session gone, resuming"), [{:resume, m.session_id}]}

  defp result(m, {:resume_view, _id}, {:ok, id}), do: {m, [{:view, id}]}
  defp result(m, {:resume_view, _id}, {:error, error}), do: {notice(m, message(error)), []}

  defp result(m, {:usage_report, _period}, report) do
    tab = if m.usage_view, do: m.usage_view.tab, else: :day
    {%{m | usage_view: UsageView.new(report, tab), focus: :usage_view}, []}
  end

  defp result(m, {:open_picker, kind}, items) when is_list(items),
    do: {open_picker(m, kind, items), []}

  defp result(m, :refresh_models, items) when is_list(items),
    do: {open_picker(m, :models, items), []}

  defp result(m, {:open_picker, :skills}, {skills, stats}) when is_list(skills),
    do: {open_picker(m, :skills, {skills, stats}), []}

  defp result(m, {:open_picker, :panels}, {active, structures}) when is_list(active),
    do: {open_picker(m, :panels, {active, structures}), []}

  defp result(m, {:open_picker, :panels}, {:error, error}), do: {notice(m, message(error)), []}

  defp result(m, {action, _name}, {:ok, _text})
       when action in [:activate_panel, :deactivate_panel],
       do: {m, []}

  # Activation closes the picker first, so the error reopens it; deactivation
  # keeps it open and its key handler already reopens.
  defp result(m, {:activate_panel, _name}, {:error, error}),
    do: {notice(m, message(error)), [{:open_picker, :panels}]}

  defp result(m, {:deactivate_panel, _name}, {:error, error}), do: {notice(m, message(error)), []}

  defp result(m, {:run_panel_action, _name, _action}, {:error, error}) do
    text = if is_binary(error), do: error, else: message(error)
    {notice(m, text), []}
  end

  defp result(m, {:delete_panel_structure, _scope, name}, :ok),
    do: {notice(m, "deleted structure #{name}"), [{:open_picker, :panels}]}

  defp result(m, {:delete_panel_structure, _scope, _name}, {:error, error}),
    do: {notice(m, message(error)), [{:open_picker, :panels}]}

  defp result(m, {:open_picker, {:panel, _name}}, {:error, error}),
    do: {notice(m, message(error)), []}

  defp result(m, {:open_picker, {:plugin, _id} = kind}, {:ok, plugin}),
    do: {open_picker(m, kind, plugin), []}

  defp result(m, {:open_picker, {:plugin, id}}, {:error, _unknown}),
    do: {notice(m, "plugin #{id} is no longer declared"), [{:open_picker, :plugins}]}

  defp result(m, {:set_secret, key, _value}, :ok),
    do: {notice(m, "#{key} saved to the OS keychain"), []}

  defp result(m, {:set_secret, _key, _value}, {:error, message}), do: {notice(m, message), []}

  defp result(m, {:open_picker, :settings}, {entries, problems}) do
    m = open_picker(m, :settings, entries)
    {if(problems == [], do: m, else: notice(m, Enum.join(problems, "; "))), []}
  end

  defp result(m, {:set_setting, key, "default"}, :ok),
    do: {notice(remeasure(m), "#{key} reset"), []}

  defp result(m, {:set_setting, key, value}, :ok),
    do: {notice(remeasure(m), "#{key} set to #{value}"), []}

  defp result(m, {:cycle_setting, "tui.diff_panel"}, :ok) do
    m = remeasure(m)
    {notice(m, "diff panel " <> if(m.diff_side, do: "on", else: "off")), []}
  end

  defp result(m, {kind, _key}, :ok) when kind in [:cycle_setting, :reset_setting],
    do: {remeasure(m), []}

  defp result(m, {kind, _key}, {:error, message})
       when kind in [:cycle_setting, :reset_setting],
       do: {notice(m, message), []}

  defp result(m, {:set_setting, _key, _value}, {:error, message}),
    do: {notice(m, message), []}

  defp result(m, {:mcp_tool, _server, _tool, _enabled}, {:error, error}),
    do: {notice(m, message(error)), []}

  defp result(m, {:mcp_server, _server, _enabled}, {:error, error}),
    do: {notice(m, message(error)), []}

  defp result(m, {:mcp_lifecycle, _server, _lifecycle}, {:error, error}),
    do: {notice(m, message(error)), []}

  defp result(m, {:set_model, model}, :ok),
    do: {notice(set_model(m, model), "model set to #{model}"), []}

  defp result(m, {:set_model, _model}, {:error, error}), do: {notice(m, message(error)), []}

  defp result(m, {:set_mode, mode}, :ok),
    do: {notice(%{m | permission_mode: mode}, "mode: #{mode}"), []}

  defp result(m, {:set_mode, _mode}, {:error, error}), do: {notice(m, message(error)), []}

  defp result(m, {action, _arg}, {:ok, id}) when action in [:start, :resume, :fork],
    do: {m, [{:switch, id}]}

  defp result(m, {action, _arg}, {:error, error}) when action in [:start, :resume, :fork],
    do: {notice(m, message(error)), []}

  defp result(m, {:switch, id}, :ok) do
    still_running = if m.status == :idle, do: "", else: "; previous session still running"
    m = %{m | session_id: id, root_id: id, running_agents: 0, left_running: m.running_agents}
    {notice(m, "switched to #{short(id)}" <> still_running), [:attach]}
  end

  defp result(m, {:kill_job, id}, {:error, :unknown}), do: {notice(m, "no job #{id}"), []}

  defp result(m, {:kill_job, id}, {:error, :finished}),
    do: {notice(m, "job #{id} already finished"), []}

  defp result(m, {:kill_job, _id}, {:error, error}), do: {notice(m, message(error)), []}

  defp result(m, {:stop_agent, handle}, {:error, :unknown}),
    do: {notice(m, "no agent #{handle} in this team"), []}

  defp result(m, {:stop_agent, _handle}, {:error, error}), do: {notice(m, message(error)), []}

  defp result(m, :agents_view, roster) when is_list(roster) do
    live = Enum.reject(roster, &(&1.status == :stopped))
    view = m.agents_view || AgentsView.new(m.transcript.reasoning?)
    shown = AgentsView.session_ids(view)
    gone = shown -- Enum.map(live, & &1.session_id)
    new = Enum.reject(live, &(&1.session_id in shown))
    unwatch = if gone == [], do: [], else: [{:unwatch_agents, gone}]

    if live == [] do
      {notice(%{m | agents_view: nil, focus: :input}, "no agents running"), unwatch}
    else
      m = %{m | agents_view: AgentsView.remove(view, gone), focus: :agents_view}
      {m, unwatch ++ if(new == [], do: [], else: [{:watch_agents, new}])}
    end
  end

  defp result(%__MODULE__{agents_view: %AgentsView{} = view} = m, {:watch_agents, _}, loaded),
    do: {%{m | agents_view: AgentsView.add(view, loaded, agents_area(m, rows(m)))}, []}

  defp result(m, {:prompt_agent, id, text}, {:error, %SessionBusy{}}) do
    case m.agents_view && Enum.find(m.agents_view.tiles, &(&1.session_id == id)) do
      %{textarea: textarea} -> ExRatatui.textarea_set_value(textarea, text)
      nil -> :ok
    end

    {notice(m, "queue full"), []}
  end

  defp result(m, {:prompt_agent, _id, _text}, {:error, %SessionNotFound{}}),
    do: {notice(m, "agent stopped"), [:agents_view]}

  defp result(m, {:prompt_agent, _id, _text}, {:error, error}),
    do: {notice(m, message(error)), []}

  defp result(m, {:timer, :start}, {:ok, timer}), do: {%{m | timer: timer}, []}
  defp result(m, {:timer, :stop}, _result), do: {%{m | timer: nil}, []}

  defp result(m, {:login, start}, {:ok, url}) when start in [:start, :claude] do
    text =
      "Open this URL to sign in to #{plan_name(start)}: #{url}. If the browser cannot reach this " <>
        "machine, run /login <the address it was redirected to>."

    {say(m, text), [{:open_browser, url}]}
  end

  defp result(m, {:login, start}, {:error, :login_unavailable}) when start in [:start, :claude],
    do: {say(m, "#{plan_name(start)} sign-in is unavailable, try again"), []}

  defp result(m, {:login, start}, {:error, error}) when start in [:start, :claude],
    do: {say(m, message(error)), []}

  defp result(m, {:login, {:complete, _url}}, {:error, :invalid_url}),
    do: {say(m, "not a sign-in redirect URL"), []}

  defp result(m, {:login, {:complete, _url}}, {:error, :no_pending_login}),
    do: {say(m, "no sign-in in progress, run /login first"), []}

  defp result(m, :logout, :ok),
    do: {say(m, "signed out of ChatGPT"), []}

  defp result(m, :logout, {:error, :sign_out_failed}),
    do: {say(m, "could not sign out of ChatGPT, try again"), []}

  defp result(m, {:logout, :claude}, :ok),
    do: {say(m, "signed out of Claude"), []}

  defp result(m, {:logout, :claude}, {:error, :sign_out_failed}),
    do: {say(m, "could not sign out of Claude, try again"), []}

  defp result(m, {:save_api_key, provider, _key}, :ok),
    do:
      {say(m, "#{provider.name} API key saved to the OS keychain"), [{:adopt_model, provider.id}]}

  # After a sign-in, a session whose model has no credentials moves to the
  # first model of the provider just signed in to.
  defp result(m, {:adopt_model, provider}, models) when is_list(models) do
    usable? = Enum.any?(models, &(&1.spec == m.model_name))

    case Enum.find(models, &String.starts_with?(&1.spec, "#{provider}:")) do
      %{spec: spec} when not usable? -> {m, [{:set_model, spec}]}
      _keep -> {m, []}
    end
  end

  defp result(m, {:delete_api_key, provider}, :ok),
    do: {say(m, "#{provider.name} API key removed from the OS keychain"), []}

  defp result(m, {:save_api_key, _provider, _key}, {:error, text}), do: {say(m, text), []}

  defp result(m, {:delete_api_key, _provider}, {:error, text}), do: {say(m, text), []}

  defp result(m, {:copy, _selection}, {:ok, ""}), do: {m, []}

  defp result(m, {:copy, _selection}, {:ok, text}),
    do: {notice(%{m | register: text}, "copied #{String.length(text)} characters"), []}

  defp result(m, {:copy, _selection}, {:error, error}),
    do: {notice(m, "copy failed: " <> message(error)), []}

  defp result(m, {:edit_input, _text}, {:ok, text}) do
    ExRatatui.textarea_set_value(m.textarea, "")
    ExRatatui.textarea_insert_str(m.textarea, text)
    input_changed(%{m | repaint: true})
  end

  defp result(m, {:edit_input, _text}, {:error, :no_terminal}),
    do: {notice(m, "no terminal to open the editor in"), []}

  defp result(m, {:edit_input, _text}, {:error, {:exit, status}}),
    do: {notice(%{m | repaint: true}, "editor exited with status #{status}; input kept"), []}

  defp result(m, _effect, _result), do: {m, []}

  defp load(m, %{info: info, status: status, history: history, queue: queue} = r) do
    %{
      m
      | model_name: info.model,
        handle: Map.get(info, :handle),
        permission_mode: Map.get(info, :permission_mode, :ask),
        reasoning_effort: Map.get(info, :reasoning_effort),
        cwd: info.cwd,
        status: status,
        queue: queue,
        usage: Usage.from_history(history, info.model),
        input_history: InputHistory.from_history(history),
        transcript:
          history
          |> Transcript.from_history(transcript_width(m), m.transcript.viewport, status == :idle)
          |> Transcript.set_reasoning(m.transcript.reasoning?),
        widgets: r[:widgets] || %{},
        segments: r[:segments] || %{}
    }
    |> count_agents()
  end

  defp count_agents(%__MODULE__{session_id: root, root_id: root} = m),
    do: %{m | running_agents: length(m.widgets[{"core", "agents"}] || [])}

  defp count_agents(m), do: m

  defp diff_files(%Yach.VCS{files: files}), do: files
  defp diff_files(_none), do: []

  defp clock(%__MODULE__{status: :idle} = m), do: {%{m | turn_started_at: nil}, stop_timer(m)}

  defp clock(m),
    do: {%{m | turn_started_at: m.turn_started_at || now()}, start_timer(m)}

  @doc """
  Shows the outcome of a plan sign-in, as sent to the process that started
  it by `Yach.Auth.ChatGPT` (`provider` `:chatgpt`, from `{:login, :start}`)
  or `Yach.Auth.Claude` (`:claude`, from `{:login, :claude}`). A Claude
  sign-in shows the plan Anthropic reports for the account. A sign-in that
  grants plan usage also adopts one of its models when the current one is
  unusable.
  """
  @spec auth_outcome(t(), term(), :chatgpt | :claude) :: {t(), [effect()]}
  def auth_outcome(model, outcome, provider \\ :chatgpt)

  def auth_outcome(model, {:signed_in, %{email: email} = info}, :claude) do
    text =
      "signed in to Claude" <> if(email, do: " as #{email}", else: "") <> plan(info[:profile])

    {model |> say(text) |> sync(), [{:adopt_model, :claude}]}
  end

  def auth_outcome(model, outcome, _provider) do
    effects =
      if match?({:signed_in, %{plan_usage?: true}}, outcome),
        do: [{:adopt_model, :chatgpt}],
        else: []

    {model |> say(outcome_text(outcome)) |> sync(), effects}
  end

  defp plan(%{} = profile) do
    extra = %{true => "extra usage on", false => "extra usage off"}[profile[:extra_usage?]]

    details =
      [
        profile[:organization_type],
        profile[:seat_tier] && "seat #{profile.seat_tier}",
        profile[:rate_limit_tier] && "rate limit #{profile.rate_limit_tier}",
        profile[:subscription_status] && "subscription #{profile.subscription_status}",
        extra
      ]
      |> Enum.reject(&is_nil/1)

    if details == [], do: "", else: " (#{Enum.join(details, ", ")})"
  end

  defp plan(_none), do: ""

  defp plan_name(:claude), do: "Claude"
  defp plan_name(:start), do: "ChatGPT"

  defp outcome_text({:signed_in, %{email: email, plan_usage?: true}}), do: signed_in(email)

  defp outcome_text({:signed_in, %{email: email, plan_usage?: false}}),
    do: signed_in(email) <> ", but plan usage was not granted; run /login to re-authorize"

  defp outcome_text({:login_failed, :cancelled}), do: "sign-in cancelled"
  defp outcome_text({:login_failed, %OAuthFailed{code: "access_denied"}}), do: "sign-in cancelled"
  defp outcome_text({:login_failed, :timeout}), do: "sign-in timed out"
  defp outcome_text({:login_failed, error}), do: message(error)

  defp signed_in(nil), do: "signed in to ChatGPT"
  defp signed_in(email), do: "signed in to ChatGPT as #{email}"

  @doc """
  Routes a key press by focus. Ctrl-C quits from anywhere; key releases are
  ignored.
  """
  @spec handle_key(t(), ExRatatui.Event.Key.t()) :: {:noreply | :stop, t(), [effect()]}
  def handle_key(model, key) do
    case vim_key(model, key) || key(model, key) do
      {:stop, model, effects} -> {:stop, model, effects}
      {model, effects} -> {:noreply, sync(model), effects}
    end
  end

  # Vim mode runs before the regular bindings but after dialogs, and keys it
  # leaves unmapped fall through to them. Normal mode swallows the characters
  # and deletions the input would otherwise take.
  defp vim_key(%__MODULE__{dialogs: [_ | _]}, _key), do: nil
  defp vim_key(_m, %Key{kind: "release"}), do: nil

  defp vim_key(%__MODULE__{vim: :insert, focus: :input} = m, %Key{code: "esc"}),
    do: {%{m | vim: :normal, completion: nil}, []}

  defp vim_key(%__MODULE__{vim: visual, selection: %Selection{}} = m, %Key{code: "esc"})
       when visual in @visual,
       do: {leave_visual(m), []}

  defp vim_key(%__MODULE__{vim: :normal, focus: focus} = m, key)
       when focus in [:input, :transcript, :diff, :queue],
       do: vim_press(m, focus, key)

  defp vim_key(%__MODULE__{vim: visual, selection: %Selection{}} = m, key)
       when visual in @visual,
       do: vim_press(m, :visual, key)

  defp vim_key(_m, _key), do: nil

  defp vim_press(m, keymap, key) do
    case Vim.press(m.pending, keymap, key) do
      {:pending, sequence} -> {%{m | pending: sequence}, []}
      {:command, command} -> vim(%{m | pending: ""}, command)
      :unmapped -> unmapped(%{m | pending: ""}, key)
    end
  end

  # Any other key ends the visual selection and then acts as usual.
  defp unmapped(%__MODULE__{vim: visual} = m, key) when visual in @visual,
    do: key(leave_visual(m), key)

  # Like a shell's vi mode, the next prompt starts in insert mode.
  defp unmapped(%__MODULE__{focus: :input} = m, %Key{code: "enter", modifiers: []} = key),
    do: key(%{m | vim: :insert}, key)

  defp unmapped(%__MODULE__{focus: :input} = m, %Key{code: code, modifiers: modifiers} = key) do
    typed? = modifiers in [[], ["shift"]] and String.length(code) == 1
    if typed? or code in ["backspace", "delete"], do: {m, []}, else: key(m, key)
  end

  defp unmapped(m, key), do: key(m, key)

  defp vim(m, {:key, code}), do: key(m, %Key{code: code, kind: "press"})
  defp vim(m, :cycle), do: key(m, %Key{code: "tab", kind: "press"})
  defp vim(m, {:focus, direction}), do: {focus_toward(m, direction), []}
  defp vim(m, {:dock, side}), do: {m, [{:set_setting, "tui.diff_panel_position", side}]}

  defp vim(m, {:edit, edit}),
    do: input_changed(%{m | vim: Vim.edit(m.textarea, edit, m.register)})

  defp vim(%__MODULE__{focus: :transcript} = m, edge) when edge in [:top, :bottom],
    do: {transcript(m, &Transcript.select(&1, edge)), []}

  defp vim(%__MODULE__{focus: :diff} = m, :top), do: {scroll_diff(m, -m.diff_scroll), []}

  defp vim(%__MODULE__{focus: :diff} = m, :bottom),
    do: {scroll_diff(m, DiffView.height(m.diff)), []}

  defp vim(%__MODULE__{vim: mode} = m, {:visual_mode, mode}), do: {leave_visual(m), []}

  # Starts at the selected entry's first row, else on the bottom row.
  defp vim(%__MODULE__{vim: :normal} = m, {:visual_mode, mode}) do
    %Rect{} = t = panes(m, rows(m)).transcript
    row = Transcript.selected_row(m.transcript) || t.height - 1
    selection = Selection.new(%Rect{t | width: t.width - 1}, t.x, t.y + row)
    {%{m | vim: mode, selection: selection}, []}
  end

  defp vim(m, {:visual_mode, mode}), do: {%{m | vim: mode}, []}
  defp vim(m, {:visual, motion}), do: {%{m | selection: Selection.move(m.selection, motion)}, []}
  defp vim(m, :yank_visual), do: {leave_visual(m), [{:copy, visual_selection(m)}]}

  defp vim(m, :yank) do
    case Transcript.selected_text(m.transcript) do
      nil -> {m, []}
      text -> {m, [{:copy, text}]}
    end
  end

  defp leave_visual(m), do: %{m | vim: :normal, selection: nil}

  @doc "The vim visual selection as shown and copied: whole rows in linewise mode."
  @spec visual_selection(t()) :: Selection.t()
  def visual_selection(%__MODULE__{vim: :visual_line, selection: s}), do: Selection.lines(s)
  def visual_selection(%__MODULE__{selection: s}), do: s

  # The focusable pane nearest to the focused one on `direction`'s side; a tie
  # goes to the pane best lined up with it.
  defp focus_toward(m, direction) do
    rects = focus_rects(m)
    from = rects[m.focus]

    rects
    |> Enum.map(fn {focus, rect} ->
      {focus, gap(direction, from, rect), offset(direction, from, rect)}
    end)
    |> Enum.filter(fn {_focus, gap, _offset} -> gap >= 0 end)
    |> Enum.min_by(fn {_focus, gap, offset} -> {gap, offset} end, fn -> {m.focus, 0, 0} end)
    |> then(fn {focus, _gap, _offset} -> %{m | focus: focus} end)
  end

  defp focus_rects(m) do
    rows = rows(m)
    panes = panes(m, rows)
    below = max(m.height - 1 - rows.queue - rows.widgets - rows.input - rows.questions, 0)
    input = %Rect{x: 0, y: below + rows.queue + rows.widgets, width: m.width, height: rows.input}
    queue = %Rect{x: 0, y: below, width: m.width, height: rows.queue}

    [transcript: panes.transcript, diff: panes.diff, queue: m.queue != [] && queue, input: input]
    |> Enum.filter(fn {_focus, rect} -> rect end)
    |> Map.new()
  end

  defp gap(:left, from, to), do: from.x - (to.x + to.width)
  defp gap(:right, from, to), do: to.x - (from.x + from.width)
  defp gap(:up, from, to), do: from.y - (to.y + to.height)
  defp gap(:down, from, to), do: to.y - (from.y + from.height)

  defp offset(direction, from, to) when direction in [:left, :right],
    do: abs(from.y * 2 + from.height - (to.y * 2 + to.height))

  defp offset(_direction, from, to), do: abs(from.x * 2 + from.width - (to.x * 2 + to.width))

  defp key(m, %Key{kind: "release"}), do: {m, []}
  defp key(m, %Key{code: "c", modifiers: ["ctrl"]}), do: {:stop, m, []}

  defp key(%__MODULE__{dialogs: [request | _]} = m, %Key{} = key),
    do: dialog_key(m, request, key)

  defp key(%__MODULE__{focus: :agents_view} = m, %Key{} = key), do: agents_view_key(m, key)

  defp key(m, %Key{code: "back_tab"}),
    do: {m, [{:set_mode, Mode.next(m.permission_mode)}]}

  defp key(m, %Key{code: "t", modifiers: ["ctrl"]}), do: {toggle_reasoning(m), []}

  defp key(%__MODULE__{focus: :input} = m, %Key{code: "g", modifiers: ["ctrl"]}),
    do: {m, [{:edit_input, Pastes.expand(input(m), m.pastes)}]}

  defp key(%__MODULE__{focus: focus} = m, %Key{code: "o", modifiers: ["ctrl"]})
       when focus != :usage_view,
       do: {m, [{:open_picker, :agents}]}

  defp key(%__MODULE__{session_id: id, root_id: root} = m, %Key{code: "b", modifiers: ["ctrl"]})
       when id != root,
       do: {m, [{:view, root}]}

  defp key(
         %__MODULE__{focus: :input, completion: %Completion{items: [_ | _]} = c} = m,
         %Key{code: code, modifiers: []}
       )
       when code in ["up", "down"],
       do: {%{m | completion: Completion.move(c, String.to_existing_atom(code))}, []}

  defp key(
         %__MODULE__{focus: :input, completion: %Completion{kind: :file, items: [_ | _]} = c} =
           m,
         %Key{code: code, modifiers: []}
       )
       when code in ["tab", "enter"] do
    # Deletes the `@query` mention, one codepoint per backspace.
    for _ <- 0..length(String.to_charlist(c.query)),
        do: ExRatatui.textarea_handle_key(m.textarea, "backspace")

    ExRatatui.textarea_insert_str(m.textarea, Completion.selected(c) <> " ")
    {%{m | completion: nil}, []}
  end

  defp key(
         %__MODULE__{focus: :input, completion: %Completion{items: [_ | _]} = c} = m,
         %Key{code: "tab", modifiers: []}
       ) do
    ExRatatui.textarea_set_value(m.textarea, "")
    ExRatatui.textarea_insert_str(m.textarea, Completion.selected(c) <> " ")
    {%{m | completion: nil}, []}
  end

  defp key(%__MODULE__{focus: :input} = m, %Key{code: "up", modifiers: []}) do
    {row, _col} = ExRatatui.textarea_cursor(m.textarea)

    if row == 0,
      do: recall(m, InputHistory.older(m.input_history, input(m))),
      else: forward(m, "up", [])
  end

  defp key(%__MODULE__{focus: :input} = m, %Key{code: "down", modifiers: []}) do
    {row, _col} = ExRatatui.textarea_cursor(m.textarea)

    if row == ExRatatui.textarea_line_count(m.textarea) - 1,
      do: recall(m, InputHistory.newer(m.input_history)),
      else: forward(m, "down", [])
  end

  defp key(%__MODULE__{focus: :input} = m, %Key{code: "enter", modifiers: []}) do
    text = submitted(m)
    ExRatatui.textarea_set_value(m.textarea, "")
    history = InputHistory.push(m.input_history, text)
    m = %{m | completion: nil, input_history: history, pastes: %{}}
    submit(m, text, Commands.parse(text))
  end

  defp key(%__MODULE__{focus: :input} = m, %Key{code: "enter"}), do: forward(m, "enter", [])
  defp key(%__MODULE__{focus: :input} = m, %Key{code: "esc"}), do: {m, [:cancel]}
  defp key(%__MODULE__{focus: :input} = m, %Key{code: "tab"}), do: {%{m | focus: :transcript}, []}

  defp key(%__MODULE__{focus: :input} = m, %Key{code: code, modifiers: modifiers}),
    do: forward(m, code, modifiers)

  defp key(%__MODULE__{focus: :transcript} = m, %Key{code: code})
       when code in ["up", "down", "page_up", "page_down"],
       do: {transcript(m, &Transcript.select(&1, String.to_existing_atom(code))), []}

  defp key(%__MODULE__{focus: :transcript} = m, %Key{code: "enter"}),
    do: {transcript(m, &Transcript.toggle_selected/1), []}

  defp key(%__MODULE__{focus: :transcript} = m, %Key{code: "tab"}) do
    if panes(m, rows(m)).diff,
      do: {%{m | focus: :diff}, []},
      else: {%{m | focus: after_diff(m)}, []}
  end

  defp key(%__MODULE__{focus: :diff} = m, %Key{code: "up"}), do: {scroll_diff(m, -1), []}
  defp key(%__MODULE__{focus: :diff} = m, %Key{code: "down"}), do: {scroll_diff(m, 1), []}

  defp key(%__MODULE__{focus: :diff} = m, %Key{code: code})
       when code in ["page_up", "page_down"] do
    page = max(panes(m, rows(m)).diff.height - 2, 1)
    {scroll_diff(m, if(code == "page_up", do: -page, else: page)), []}
  end

  defp key(%__MODULE__{focus: :diff} = m, %Key{code: "tab"}),
    do: {%{m | focus: after_diff(m)}, []}

  defp key(%__MODULE__{focus: :queue} = m, %Key{code: "up"}),
    do: {%{m | queue_selected: max(m.queue_selected - 1, 0)}, []}

  defp key(%__MODULE__{focus: :queue} = m, %Key{code: "down"}),
    do: {%{m | queue_selected: m.queue_selected + 1}, []}

  defp key(%__MODULE__{focus: :queue} = m, %Key{code: code}) when code in ["delete", "backspace"],
    do: {m, [{:dequeue, Enum.at(m.queue, m.queue_selected).prompt_id}]}

  defp key(%__MODULE__{focus: :queue} = m, %Key{code: "tab"}), do: {%{m | focus: :input}, []}

  defp key(%__MODULE__{focus: :usage_view} = m, %Key{code: direction})
       when direction in ["left", "right"],
       do:
         {%{
            m
            | usage_view: UsageView.switch_tab(m.usage_view, String.to_existing_atom(direction))
          }, []}

  defp key(%__MODULE__{focus: :usage_view} = m, %Key{code: direction})
       when direction in ["up", "down"] do
    period = UsageView.next_period(m.usage_view.report.period, String.to_existing_atom(direction))
    {m, [{:usage_report, period}]}
  end

  defp key(%__MODULE__{focus: :usage_view} = m, %Key{code: "esc"}),
    do: {%{m | usage_view: nil, focus: :input}, []}

  defp key(%__MODULE__{focus: :picker} = m, %Key{code: direction})
       when direction in ["up", "down"],
       do: {%{m | picker: Picker.move(m.picker, String.to_existing_atom(direction))}, []}

  defp key(%__MODULE__{focus: :picker, picker: %Picker{kind: :mcp_tools} = picker} = m, %Key{
         code: code,
         modifiers: []
       })
       when code in ["enter", " "] do
    case Picker.selected_value(picker) do
      nil ->
        {m, []}

      tool ->
        {%{m | picker: Picker.toggle_tool(picker)},
         [{:mcp_tool, picker.server, tool.name, not tool.enabled}]}
    end
  end

  defp key(%__MODULE__{focus: :picker, picker: %Picker{kind: :mcp_tools}} = m, %Key{code: "esc"}),
    do: {m, [{:open_picker, :mcp}]}

  defp key(%__MODULE__{focus: :picker, picker: %Picker{kind: :mcp} = picker} = m, %Key{
         code: "r",
         modifiers: ["ctrl"]
       }) do
    case Picker.selected_value(picker) do
      nil -> {m, []}
      server -> {m, [{:command, "mcp", "reconnect " <> server.id}, {:open_picker, :mcp}]}
    end
  end

  defp key(%__MODULE__{focus: :picker, picker: %Picker{kind: :mcp} = picker} = m, %Key{
         code: "f",
         modifiers: ["ctrl"]
       }) do
    case Picker.selected_value(picker) do
      nil -> {m, []}
      server -> {m, [{:command, "mcp", "refresh " <> server.id}, {:open_picker, :mcp}]}
    end
  end

  defp key(%__MODULE__{focus: :picker, picker: %Picker{kind: :mcp} = picker} = m, %Key{
         code: "l",
         modifiers: ["ctrl"]
       }) do
    case Picker.selected_value(picker) do
      nil -> {m, []}
      server -> {m, auth_command(server)}
    end
  end

  defp key(%__MODULE__{focus: :picker, picker: %Picker{kind: :mcp} = picker} = m, %Key{
         code: "k",
         modifiers: ["ctrl"]
       }) do
    case Picker.selected_value(picker) do
      nil ->
        {m, []}

      server ->
        lifecycle = if server.lifecycle == :keep_alive, do: :lazy, else: :keep_alive
        {m, [{:mcp_lifecycle, server.id, lifecycle}, {:open_picker, :mcp}]}
    end
  end

  defp key(%__MODULE__{focus: :picker, picker: %Picker{kind: :plugins} = picker} = m, %Key{
         code: " ",
         modifiers: []
       }) do
    case Picker.selected_value(picker) do
      nil -> {m, []}
      %{status: :stopped, id: id} -> {m, plugin_command("start", id)}
      %{id: id} -> {m, plugin_command("stop", id)}
    end
  end

  defp key(%__MODULE__{focus: :picker, picker: %Picker{kind: :plugins} = picker} = m, %Key{
         code: "r",
         modifiers: ["ctrl"]
       }) do
    case Picker.selected_value(picker) do
      nil -> {m, []}
      %{id: id} -> {m, plugin_command("restart", id)}
    end
  end

  defp key(%__MODULE__{focus: :picker, picker: %Picker{kind: :plugin}} = m, %Key{code: "esc"}),
    do: {m, [{:open_picker, :plugins}]}

  defp key(%__MODULE__{focus: :picker, picker: %Picker{kind: :plugin} = picker} = m, %Key{
         code: code
       })
       when code in ["enter", "delete"] do
    reopen = {:plugin, picker.plugin.id}

    case {code, Picker.selected_value(picker)} do
      {"enter", %{key: _} = entry} -> setting_enter(m, entry, reopen)
      {"delete", %{key: key}} -> {m, [{:reset_setting, key}, {:open_picker, reopen}]}
      _info -> {m, []}
    end
  end

  defp key(%__MODULE__{focus: :picker, picker: %Picker{kind: :agents} = picker} = m, %Key{
         code: "x",
         modifiers: ["ctrl"]
       }) do
    case Picker.selected_value(picker) do
      %{handle: handle} -> {m, [{:stop_agent, handle}, {:open_picker, :agents}]}
      _root_or_none -> {m, []}
    end
  end

  defp key(%__MODULE__{focus: :picker, picker: %Picker{kind: :jobs} = picker} = m, %Key{
         code: "x",
         modifiers: ["ctrl"]
       }) do
    case Picker.selected_value(picker) do
      %{status: :running, id: id} -> {m, [{:kill_job, id}, {:open_picker, :jobs}]}
      _finished_or_none -> {m, []}
    end
  end

  defp key(%__MODULE__{focus: :picker, picker: %Picker{kind: :job_output}} = m, %Key{code: "esc"}),
       do: {m, [{:open_picker, :jobs}]}

  defp key(%__MODULE__{focus: :picker, picker: %Picker{kind: :panels} = picker} = m, %Key{
         code: "x",
         modifiers: ["ctrl"]
       }) do
    case Picker.selected_value(picker) do
      {:active, %{"name" => name}} -> {m, [{:deactivate_panel, name}, {:open_picker, :panels}]}
      _structure_or_none -> {m, []}
    end
  end

  defp key(%__MODULE__{focus: :picker, picker: %Picker{kind: :panels} = picker} = m, %Key{
         code: "delete",
         modifiers: []
       }) do
    with {:structure, name} <- Picker.selected_value(picker),
         {:ok, scope} <- Map.fetch(picker.panel_scopes, name) do
      request = %{
        request_id: {:delete_panel_structure, scope, name},
        kind: :confirm,
        prompt: "Delete the #{scope} structure #{name}? Active panels will stay open.",
        source: "panels"
      }

      {%{m | dialogs: [request]}, []}
    else
      _other -> {m, []}
    end
  end

  defp key(%__MODULE__{focus: :picker, picker: %Picker{kind: :panel}} = m, %Key{code: "esc"}),
    do: {m, [{:open_picker, :panels}]}

  defp key(%__MODULE__{focus: :picker, picker: %Picker{kind: :skills} = picker} = m, %Key{
         code: " ",
         modifiers: []
       }) do
    case Picker.selected_value(picker) do
      nil -> {m, []}
      skill -> {m, [{:skill, skill.name, not skill.enabled}, {:open_picker, :skills}]}
    end
  end

  defp key(%__MODULE__{focus: :picker, picker: %Picker{kind: :mcp} = picker} = m, %Key{
         code: " ",
         modifiers: []
       }) do
    case Picker.selected_value(picker) do
      nil -> {m, []}
      server -> {m, [{:mcp_server, server.id, not server.enabled}, {:open_picker, :mcp}]}
    end
  end

  defp key(%__MODULE__{focus: :picker, picker: %Picker{kind: :settings} = picker} = m, %Key{
         code: "enter"
       }) do
    case Picker.selected_value(picker) do
      nil -> {m, []}
      entry -> setting_enter(m, entry, :settings)
    end
  end

  defp key(%__MODULE__{focus: :picker, picker: %Picker{kind: :settings} = picker} = m, %Key{
         code: code
       })
       when code in ["left", "right", "tab"] do
    direction = if code == "left", do: :left, else: :right
    {%{m | picker: Picker.switch_tab(picker, direction)}, []}
  end

  defp key(%__MODULE__{focus: :picker, picker: %Picker{kind: :settings} = picker} = m, %Key{
         code: "delete"
       }) do
    case Picker.selected_value(picker) do
      nil -> {m, []}
      entry -> {m, [{:reset_setting, entry.key}, {:open_picker, :settings}]}
    end
  end

  defp key(%__MODULE__{focus: :picker, picker: picker} = m, %Key{code: "enter"}) do
    closed = %{m | picker: nil, focus: :input}
    picker_enter(picker.kind, Picker.selected_value(picker), closed, m)
  end

  defp key(%__MODULE__{focus: :picker} = m, %Key{code: "esc"}),
    do: {%{m | picker: nil, focus: :input}, []}

  defp key(%__MODULE__{focus: :picker} = m, %Key{code: "backspace"}),
    do: {%{m | picker: Picker.filter(m.picker, :backspace)}, []}

  defp key(%__MODULE__{focus: :picker} = m, %Key{code: code, modifiers: modifiers})
       when modifiers in [[], ["shift"]] do
    if String.length(code) == 1,
      do: {%{m | picker: Picker.filter(m.picker, code)}, []},
      else: {m, []}
  end

  defp key(%__MODULE__{focus: focus} = m, %Key{code: "esc"})
       when focus in [:transcript, :diff, :queue],
       do: {%{m | focus: :input}, []}

  defp key(m, _key), do: {m, []}

  # Toggles cycle in place and `reopen` the picker; a secret asks for its
  # value masked; anything else pre-fills the prompt with `/settings`.
  defp setting_enter(m, %{type: type, key: key}, reopen) when type == :boolean or is_tuple(type),
    do: {m, [{:cycle_setting, key}, {:open_picker, reopen}]}

  defp setting_enter(m, %{type: :secret, key: key}, _reopen) do
    request = %{
      request_id: :secret,
      kind: :secret,
      prompt: "Paste the value of #{key}. It is saved to the OS keychain.",
      source: "settings",
      input: "",
      setting: key
    }

    m = close_dialog(%{m | picker: nil, focus: :input}, :secret)
    {%{m | dialogs: m.dialogs ++ [request]}, []}
  end

  defp setting_enter(m, entry, _reopen) do
    ExRatatui.textarea_set_value(m.textarea, "")

    ExRatatui.textarea_insert_str(
      m.textarea,
      "/settings #{entry.key} #{Yach.Settings.format(entry.type, entry.value)}"
    )

    {%{m | picker: nil, focus: :input}, []}
  end

  defp plugin_command(action, id),
    do: [{:command, "plugins", "#{action} #{id}"}, {:open_picker, :plugins}]

  defp after_diff(%__MODULE__{queue: []}), do: :input
  defp after_diff(_m), do: :queue

  defp picker_enter(_kind, nil, closed, _m), do: {closed, []}

  defp picker_enter(kind, id, closed, _m) when kind in [:sessions, :project_sessions],
    do: {closed, [{:resume, id}]}

  defp picker_enter(:messages, row_id, closed, _m), do: {closed, [{:fork, row_id}]}
  defp picker_enter(:models, spec, closed, _m), do: {closed, [{:set_model, spec}]}

  defp picker_enter(:skills, %{enabled: true, name: name}, closed, _m),
    do: {closed, [{:command, "skill", name}]}

  defp picker_enter(:skills, skill, _closed, m), do: disabled_skill(m, skill)

  defp picker_enter(:mcp, server, _closed, m),
    do: {m, [{:open_picker, {:mcp_tools, server.id}}]}

  defp picker_enter(:plugins, plugin, _closed, m),
    do: {m, [{:open_picker, {:plugin, plugin.id}}]}

  defp picker_enter(:tools, _spec, closed, _m), do: {closed, []}
  defp picker_enter(:jobs, job, _closed, m), do: {m, [{:open_picker, {:job_output, job.id}}]}
  defp picker_enter(:job_output, _line, _closed, m), do: {m, [{:open_picker, :jobs}]}

  defp picker_enter(:panels, {:active, %{"name" => name}}, _closed, m),
    do: {m, [{:open_picker, {:panel, name}}]}

  defp picker_enter(:panels, {:structure, name}, closed, _m),
    do: {closed, [{:activate_panel, name}]}

  defp picker_enter(:panels, :header, _closed, m), do: {m, []}

  defp picker_enter(:panel, {:action, action}, closed, %{picker: %{panel: %{"name" => name}}}),
    do: {closed, [{:run_panel_action, name, action}]}

  defp picker_enter(:panel, _field, _closed, m), do: {m, [{:open_picker, :panels}]}

  defp picker_enter(:login, %{id: :chatgpt}, closed, _m), do: {closed, [{:login, :start}]}
  defp picker_enter(:login, %{id: :claude}, closed, _m), do: {closed, [{:login, :claude}]}
  defp picker_enter(:login, provider, closed, _m), do: {ask_api_key(closed, provider), []}
  defp picker_enter(:logout, %{id: :chatgpt}, closed, _m), do: {closed, [:logout]}
  defp picker_enter(:logout, %{id: :claude}, closed, _m), do: {closed, [{:logout, :claude}]}
  defp picker_enter(:logout, provider, closed, _m), do: {closed, [{:delete_api_key, provider}]}
  defp picker_enter(:agents, :root, closed, m), do: {closed, [{:view, m.root_id}]}

  defp picker_enter(:agents, %{status: :stopped, session_id: id}, closed, _m),
    do: {closed, [{:resume_view, id}]}

  defp picker_enter(:agents, %{session_id: id}, closed, _m), do: {closed, [{:view, id}]}

  defp disabled_skill(m, skill),
    do: {notice(m, "#{skill.name} is disabled, press space to enable it"), []}

  defp dialog_key(m, _request, %Key{code: "g", modifiers: ["ctrl"]}), do: {m, [:cancel]}

  defp dialog_key(m, %{input: _} = request, %Key{code: "enter", modifiers: []}),
    do: answer(m, request, {:ok, request.input})

  defp dialog_key(m, %{input: _} = request, %Key{code: "esc", modifiers: []}),
    do: answer(m, request, {:error, :cancelled})

  defp dialog_key(m, %{input: _} = request, %Key{code: "backspace"}),
    do: {put_input(m, String.slice(request.input, 0..-2//1)), []}

  defp dialog_key(m, %{input: _} = request, %Key{code: code, modifiers: modifiers})
       when modifiers in [[], ["shift"]] do
    if String.length(code) == 1, do: {put_input(m, request.input <> code), []}, else: {m, []}
  end

  defp dialog_key(m, %{input: _}, _key), do: {m, []}

  defp dialog_key(m, %{kind: :select} = r, %Key{code: "up", modifiers: []}),
    do: {put_dialog(m, %{r | selected: max(r.selected - 1, 0)}), []}

  defp dialog_key(m, %{kind: :select} = r, %Key{code: "down", modifiers: []}),
    do: {put_dialog(m, %{r | selected: min(r.selected + 1, length(r.options))}), []}

  defp dialog_key(m, %{kind: :select, multi: true} = r, %Key{code: " ", modifiers: []})
       when r.selected < length(r.options) do
    checked =
      if MapSet.member?(r.checked, r.selected),
        do: MapSet.delete(r.checked, r.selected),
        else: MapSet.put(r.checked, r.selected)

    {put_dialog(m, %{r | checked: checked}), []}
  end

  defp dialog_key(m, %{kind: :select} = r, %Key{code: "enter", modifiers: []}) do
    cond do
      r.selected == length(r.options) -> {put_dialog(m, Map.put(r, :input, "")), []}
      r.multi and MapSet.size(r.checked) > 0 -> answer(m, r, {:ok, labels(r, r.checked)})
      true -> answer(m, r, {:ok, labels(r, [r.selected])})
    end
  end

  defp dialog_key(m, %{kind: :select} = r, %Key{code: "esc", modifiers: []}),
    do: answer(m, r, {:error, :cancelled})

  defp dialog_key(m, %{kind: :select}, _key), do: {m, []}

  defp dialog_key(m, request, %Key{code: code, modifiers: []}) when code in ["y", "enter"],
    do: answer(m, request, {:ok, true})

  defp dialog_key(m, request, %Key{code: "n", modifiers: []}),
    do: answer(m, request, {:ok, false})

  defp dialog_key(m, request, %Key{code: "esc", modifiers: []}),
    do: answer(m, request, {:error, :cancelled})

  defp dialog_key(m, _request, _key), do: {m, []}

  defp answer(m, %{request_id: {:delete_panel_structure, _scope, _name} = id}, reply) do
    effects = if reply == {:ok, true}, do: [id], else: []
    {close_dialog(m, id), effects}
  end

  defp answer(m, %{request_id: id} = request, reply) do
    m = close_dialog(m, id)

    case {request.kind, reply} do
      {:trust, {:ok, true}} -> {m, [{:trust, m.cwd}]}
      {:trust, _declined} -> {m, []}
      {:api_key, {:ok, key}} -> {m, save_api_key(request.provider, String.trim(key))}
      {:api_key, _cancelled} -> {m, []}
      {:secret, {:ok, value}} -> {m, set_secret(request.setting, String.trim(value))}
      {:secret, _cancelled} -> {m, []}
      {:select, {:ok, text}} when is_binary(text) -> {m, [{:ui_reply, id, {:ok, [text]}}]}
      {_kind, reply} -> {m, [{:ui_reply, id, reply}]}
    end
  end

  defp labels(request, indexes) do
    for {%{label: label}, index} <- Enum.with_index(request.options),
        index in indexes,
        do: label
  end

  defp set_secret(_key, ""), do: []
  defp set_secret(key, value), do: [{:set_secret, key, value}]

  defp save_api_key(_provider, ""), do: []
  defp save_api_key(provider, key), do: [{:save_api_key, provider, key}]

  defp ask_api_key(m, provider) do
    request = %{
      request_id: :api_key,
      kind: :api_key,
      prompt: "Paste your #{provider.name} API key. It is saved to the OS keychain.",
      source: "login",
      input: "",
      provider: provider
    }

    m = close_dialog(m, :api_key)
    %{m | dialogs: m.dialogs ++ [request]}
  end

  defp dialog_request(%{agent: agent} = request) when is_binary(agent),
    do: dialog_request(%{request | agent: nil, prompt: "[#{agent}] " <> request.prompt})

  defp dialog_request(%{kind: :input} = request),
    do: request |> Map.take(@request_keys) |> Map.put(:input, "")

  defp dialog_request(%{kind: :select} = request),
    do: request |> Map.take(@select_keys) |> Map.merge(%{selected: 0, checked: MapSet.new()})

  defp dialog_request(request), do: Map.take(request, @request_keys)

  defp put_input(m, text), do: put_dialog(m, %{hd(m.dialogs) | input: text})

  defp put_dialog(%__MODULE__{dialogs: [_ | rest]} = m, request),
    do: %{m | dialogs: [request | rest]}

  defp submit(m, "", :text), do: {m, []}
  defp submit(m, text, :text), do: {m, [{:prompt, text}]}
  defp submit(m, _text, {:command, :quit}), do: {:stop, m, []}

  defp submit(m, _text, {:command, :new}),
    do:
      {m,
       [
         {:start,
          model: m.model_name, cwd: m.cwd, mode: m.permission_mode, effort: m.reasoning_effort}
       ]}

  defp submit(m, _text, {:command, :resume}), do: {m, [{:open_picker, :sessions}]}

  defp submit(m, _text, {:command, :sessions}),
    do: {m, [{:open_picker, {:project_sessions, m.cwd}}]}

  defp submit(m, _text, {:command, :models}), do: {m, [{:open_picker, :models}]}
  defp submit(m, _text, {:command, :refresh_models}), do: {m, [:refresh_models]}
  defp submit(m, _text, {:command, :usage}), do: {m, [{:usage_report, :week}]}
  defp submit(m, _text, {:command, :thinking}), do: {toggle_reasoning(m), []}
  defp submit(m, _text, {:command, :agents}), do: {m, [{:open_picker, :agents}]}
  defp submit(m, _text, {:command, :agents_view}), do: {m, [:agents_view]}
  defp submit(m, _text, {:command, :jobs}), do: {m, [{:open_picker, :jobs}]}
  defp submit(m, _text, {:command, :panels}), do: {m, [{:open_picker, :panels}]}
  defp submit(m, _text, {:command, :diff}), do: {m, [{:cycle_setting, "tui.diff_panel"}]}
  defp submit(m, _text, {:command, {:login, ""}}), do: {m, [{:open_picker, :login}]}
  defp submit(m, _text, {:command, {:login, url}}), do: {m, [{:login, {:complete, url}}]}
  defp submit(m, _text, {:command, :logout}), do: {m, [{:open_picker, :logout}]}
  defp submit(m, _text, {:command, {:settings, ""}}), do: {m, [{:open_picker, :settings}]}

  defp submit(m, _text, {:command, {:settings, args}}) do
    case String.split(args, ~r/\s+/, parts: 2) do
      [key, value] -> {m, [{:set_setting, key, value}]}
      [_key] -> {notice(m, "usage: /settings <key> <value>, or /settings to browse"), []}
    end
  end

  defp submit(m, _text, {:runtime, "skill", ""}), do: {m, [{:open_picker, :skills}]}
  defp submit(m, _text, {:runtime, "mcp", ""}), do: {m, [{:open_picker, :mcp}]}
  defp submit(m, _text, {:runtime, "plugins", ""}), do: {m, [{:open_picker, :plugins}]}
  defp submit(m, _text, {:runtime, "tools", ""}), do: {m, [{:open_picker, :tools}]}

  defp submit(m, _text, {:command, :fork}),
    do: {open_picker(m, :messages, Transcript.fork_candidates(m.transcript)), []}

  defp submit(m, _text, {:command, :help}),
    do: {transcript(m, &Transcript.notice(&1, help(m.commands))), []}

  defp submit(m, _text, {:runtime, name, args}), do: {m, [{:command, name, args}]}

  defp help(commands), do: Enum.map_join(commands, "\n", fn {w, d} -> "#{w}  #{d}" end)

  defp close_dialog(m, id), do: %{m | dialogs: Enum.reject(m.dialogs, &(&1.request_id == id))}

  defp ask_trust(m, true, cwd) do
    request = %{
      request_id: :trust,
      kind: :trust,
      prompt:
        "Trust project #{cwd}? Its plugins, MCP servers, rules, AGENTS.md, skills and agents will be loaded.",
      source: "core"
    }

    m = close_dialog(m, :trust)
    %{m | dialogs: m.dialogs ++ [request]}
  end

  defp ask_trust(m, _ask?, _cwd), do: m

  defp recall(m, :none), do: {m, []}

  defp recall(m, {:ok, history, text}) do
    ExRatatui.textarea_set_value(m.textarea, "")
    ExRatatui.textarea_insert_str(m.textarea, text)
    {%{m | input_history: history, completion: nil}, []}
  end

  defp forward(m, code, modifiers) do
    ExRatatui.textarea_handle_key(m.textarea, code, modifiers)
    input_changed(m)
  end

  defp agents_view_key(m, %Key{code: "esc"}) do
    {%{m | agents_view: nil, focus: :input},
     [{:unwatch_agents, AgentsView.session_ids(m.agents_view)}]}
  end

  defp agents_view_key(m, %Key{code: "tab"}),
    do: {%{m | agents_view: AgentsView.cycle(m.agents_view, 1)}, []}

  defp agents_view_key(m, %Key{code: "back_tab"}),
    do: {%{m | agents_view: AgentsView.cycle(m.agents_view, -1)}, []}

  defp agents_view_key(m, %Key{code: page}) when page in ["page_up", "page_down"] do
    view =
      AgentsView.update_focused(m.agents_view, fn tile ->
        rows = if page == "page_up", do: -tile.transcript.viewport, else: tile.transcript.viewport
        %{tile | transcript: Transcript.scroll(tile.transcript, rows)}
      end)

    {%{m | agents_view: view}, []}
  end

  defp agents_view_key(m, %Key{code: code, modifiers: modifiers}) do
    case AgentsView.focused(m.agents_view) do
      nil ->
        {m, []}

      %{textarea: textarea, session_id: id} when code == "enter" and modifiers == [] ->
        case textarea |> ExRatatui.textarea_get_value() |> String.trim() do
          "" ->
            {m, []}

          text ->
            ExRatatui.textarea_set_value(textarea, "")
            {m, [{:prompt_agent, id, text}]}
        end

      %{textarea: textarea} ->
        ExRatatui.textarea_handle_key(textarea, code, modifiers)
        {m, []}
    end
  end

  @doc """
  Inserts pasted `content` into an open input dialog, or else into the input
  when it has focus. A paste never reaches a dialog's hidden prompt. In the
  input, a long paste or an image path shows as a placeholder
  (`YachTui.Pastes`) and is expanded when the prompt is sent.
  """
  @spec paste(t(), String.t()) :: {t(), [effect()]}
  def paste(%__MODULE__{dialogs: [%{input: _} = request | _]} = model, content),
    do: {put_input(model, request.input <> content), []}

  def paste(%__MODULE__{dialogs: [_ | _]} = model, _content), do: {model, []}

  def paste(%__MODULE__{focus: :input} = model, content) do
    {text, pastes} = Pastes.collapse(model.pastes, content, model.cwd)
    ExRatatui.textarea_insert_str(model.textarea, text)
    {model, effects} = input_changed(%{model | pastes: pastes})
    {sync(model), effects}
  end

  def paste(%__MODULE__{focus: :agents_view, agents_view: view} = model, content) do
    with %{textarea: textarea} <- AgentsView.focused(view),
         do: ExRatatui.textarea_insert_str(textarea, content)

    {model, []}
  end

  def paste(model, _content), do: {model, []}

  # Refreshes the completion menu; reloads the command or file list each time
  # a `/word` or `@mention` starts, so new plugin commands and files show up.
  defp input_changed(m) do
    completion =
      Completion.match(m.commands, input(m)) || Completion.files(m.files, before_cursor(m))

    load =
      case {m.completion, completion} do
        {_, nil} -> []
        {%Completion{kind: kind}, %Completion{kind: kind}} -> []
        {_, %Completion{kind: :command}} -> [:load_commands]
        {_, %Completion{kind: :file}} -> [:load_files]
      end

    {%{m | completion: completion}, load}
  end

  defp input(m), do: ExRatatui.textarea_get_value(m.textarea)

  # The cursor line up to the cursor; the textarea counts columns in codepoints.
  defp before_cursor(m) do
    {row, col} = ExRatatui.textarea_cursor(m.textarea)

    m
    |> input()
    |> String.split("\n")
    |> Enum.at(row, "")
    |> String.to_charlist()
    |> Enum.take(col)
    |> List.to_string()
  end

  defp submitted(%__MODULE__{completion: %Completion{kind: :command, items: [_ | _]} = c}),
    do: Completion.selected(c)

  defp submitted(m), do: m |> input() |> Pastes.expand(m.pastes) |> String.trim()

  @doc """
  Opens a picker over sessions (from `Yach.Sessions.list/1`, all of them or
  only those started in one directory), fork candidates,
  models (from `Yach.Models.available/0`), skills (from `Yach.Skills.catalog/2`),
  the session's tools (from `Yach.Plugins.entries/1`), MCP servers (from `Yach.MCP.Catalog.servers/1`), the tools of one server
  (from `Yach.MCP.Catalog.tools/2`), auth providers for `/login` and
  `/logout`, the team (from `Yach.Team.roster/1`), or background jobs and
  the output of one (both from `Yach.Session.jobs/1`), or plugins (from
  `Yach.Plugins.list/1`) and one plugin (from `Yach.Plugins.details/2`).
  Reopening the server, skill, team, job or plugin list, or one plugin, over
  itself keeps the cursor; the lists keep their filter too.
  """
  @spec open_picker(
          t(),
          :sessions
          | {:project_sessions, Path.t()}
          | :messages
          | :models
          | :skills
          | :tools
          | :mcp
          | {:mcp_tools, String.t()}
          | :login
          | :logout
          | :agents
          | :jobs
          | {:job_output, String.t()}
          | :panels
          | {:panel, String.t()}
          | :plugins
          | {:plugin, String.t()}
          | :settings,
          [term()] | {[term()], [term()]} | map()
        ) :: t()
  def open_picker(model, :sessions, items),
    do: %{model | picker: Picker.sessions(items), focus: :picker}

  def open_picker(model, {:project_sessions, _cwd}, items),
    do: %{model | picker: Picker.sessions(items, :project_sessions), focus: :picker}

  def open_picker(model, :messages, items),
    do: %{model | picker: Picker.messages(items), focus: :picker}

  def open_picker(model, :models, items),
    do: %{model | picker: Picker.models(items, model.model_name), focus: :picker}

  def open_picker(model, :tools, items),
    do: %{model | picker: Picker.tools(items), focus: :picker}

  def open_picker(%__MODULE__{picker: %Picker{kind: kind} = old} = model, kind, items)
      when kind in @reopenable do
    picker = Picker.filter(build_picker(kind, items, old), old.query)
    selected = min(old.selected, max(length(picker.items) - 1, 0))
    picker = %{picker | selected: selected}
    # A header row may now sit where the cursor was, as after deactivating a panel.
    picker = if Picker.selected_value(picker) == :header, do: Picker.first(picker), else: picker
    %{model | picker: picker, focus: :picker}
  end

  def open_picker(model, kind, items) when kind in @reopenable,
    do: %{model | picker: build_picker(kind, items, nil), focus: :picker}

  def open_picker(model, {:plugin, id}, plugin) do
    picker = Picker.plugin(plugin)

    picker =
      case model.picker do
        %Picker{kind: :plugin, plugin: %{id: ^id}, selected: selected} ->
          %{picker | selected: min(selected, max(length(picker.items) - 1, 0))}

        _other ->
          picker
      end

    %{model | picker: picker, focus: :picker}
  end

  def open_picker(model, {:mcp_tools, server}, items),
    do: %{model | picker: Picker.mcp_tools(server, items), focus: :picker}

  def open_picker(model, {:panel, name}, panels) do
    case Enum.find(panels, &(&1["name"] == name)) do
      nil ->
        notice(open_picker(model, :panels, {panels, []}), "panel #{name} is no longer active")

      panel ->
        %{model | picker: Picker.panel(panel), focus: :picker}
    end
  end

  def open_picker(model, {:job_output, id}, jobs) do
    case Enum.find(jobs, &(&1.id == id)) do
      nil -> notice(open_picker(model, :jobs, jobs), "job #{id} is no longer kept")
      job -> %{model | picker: Picker.job_output(job), focus: :picker}
    end
  end

  def open_picker(model, kind, items) when kind in [:login, :logout],
    do: %{model | picker: Picker.providers(kind, items), focus: :picker}

  defp build_picker(:skills, {skills, stats}, _old), do: Picker.skills(skills, stats)
  defp build_picker(:mcp, items, _old), do: Picker.mcp(items)
  defp build_picker(:plugins, items, _old), do: Picker.plugins(items)
  defp build_picker(:agents, items, _old), do: Picker.agents(items)
  defp build_picker(:jobs, items, _old), do: Picker.jobs(items)
  defp build_picker(:panels, {active, structures}, _old), do: Picker.panels(active, structures)
  defp build_picker(:settings, items, old), do: Picker.settings(items, old && old.tab)

  @doc """
  Routes a mouse event. The wheel scrolls the diff panel when the pointer is
  over it and the transcript otherwise, and clicking or dragging the
  transcript's scrollbar column jumps to that position. Popups and dialogs
  keep both still. A left-button drag over the rest of the transcript
  selects text, copied on release.
  """
  @spec handle_mouse(t(), Mouse.t()) :: {t(), [effect()]}
  def handle_mouse(%__MODULE__{} = m, %Mouse{kind: kind, x: x, y: y})
      when kind in ["scroll_up", "scroll_down"] do
    rows = if kind == "scroll_up", do: -@wheel_rows, else: @wheel_rows

    cond do
      not transcript_visible?(m) -> {m, []}
      inside?(panes(m, rows(m)).diff, x, y) -> {scroll_diff(m, rows), []}
      true -> {scroll_transcript(m, rows), []}
    end
  end

  def handle_mouse(%__MODULE__{selection: %Selection{} = s} = m, %Mouse{kind: "drag", x: x, y: y}),
      do: {%{m | selection: Selection.extend(s, x, y)}, []}

  def handle_mouse(%__MODULE__{selection: %Selection{} = s} = m, %Mouse{kind: "up"}),
    do: {%{m | selection: nil}, if(Selection.empty?(s), do: [], else: [{:copy, s}])}

  def handle_mouse(%__MODULE__{} = m, %Mouse{kind: kind, button: "left", x: x, y: y})
      when kind in ["down", "drag"] do
    %Rect{} = t = panes(m, rows(m)).transcript
    text = %Rect{t | width: t.width - 1}

    cond do
      not transcript_visible?(m) -> {m, []}
      inside?(%Rect{t | x: t.x + t.width - 1, width: 1}, x, y) -> {jump_to_row(m, y - t.y), []}
      kind == "down" and inside?(text, x, y) -> {%{m | selection: Selection.new(text, x, y)}, []}
      true -> {m, []}
    end
  end

  def handle_mouse(m, %Mouse{}), do: {m, []}

  @doc "Applies a new terminal size."
  @spec resize(t(), non_neg_integer(), non_neg_integer()) :: t()
  def resize(model, width, height), do: sync(%{model | width: width, height: height})

  @doc "Advances the elapsed clock of the running turn."
  @spec tick(t()) :: t()
  def tick(%__MODULE__{turn_started_at: nil} = model), do: model
  def tick(model), do: %{model | elapsed: div(now() - model.turn_started_at, 1000)}

  @doc """
  Rows taken by the queue, plugin widgets (of which `panels` go to the panel
  blocks), the input box and the inline question panel; shared with
  `YachTui.View`.
  """
  @spec rows(t()) :: %{
          queue: non_neg_integer(),
          widgets: non_neg_integer(),
          panels: non_neg_integer(),
          input: pos_integer(),
          questions: non_neg_integer()
        }
  def rows(model) do
    input = min(input_lines(model) + 2, 8)
    queue = min(length(model.queue), 3)
    {widgets, panels} = widget_rows(model)
    budget = max(model.height - 1 - input - queue - widgets - 5, 3)

    %{
      queue: queue,
      widgets: widgets,
      panels: panels,
      input: input,
      questions: question_rows(model, budget)
    }
  end

  # Rows the prompt fills inside the bordered input box, soft wraps included.
  # Approximates the textarea's `:word_or_glyph` wrap: words move to the next
  # row when they do not fit, and words wider than the box break mid-word.
  defp input_lines(model) do
    width = max(model.width - 2, 1)

    model.textarea
    |> ExRatatui.textarea_get_value()
    |> String.split("\n")
    |> Enum.map(&wrapped_rows(&1, width))
    |> Enum.sum()
  end

  defp wrapped_rows(line, width) do
    {rows, _col} =
      line
      |> String.split(" ")
      |> Enum.reduce({1, 0}, fn word, {rows, col} ->
        length = String.length(word)

        cond do
          col == 0 -> place(rows, length, width)
          col + 1 + length <= width -> {rows, col + 1 + length}
          true -> place(rows + 1, length, width)
        end
      end)

    rows
  end

  defp place(rows, length, width) when length <= width, do: {rows, length}
  defp place(rows, length, width), do: {rows + div(length - 1, width), rem(length - 1, width) + 1}

  # The oldest dialog is the one on screen; only select requests (the ask tool)
  # are drawn inline, the rest stay popups.
  defp question_rows(%__MODULE__{dialogs: [%{kind: :select} = request | _]} = model, budget),
    do: YachTui.Question.height(request, max(model.width, 20), budget)

  defp question_rows(_model, _budget), do: 0

  # `{rows, panel rows}`: the panel blocks up to half the screen, up to 5
  # widget lines plus the agents padding, and a blank row separating them
  # from the input.
  defp widget_rows(model) do
    padding = if Map.has_key?(model.widgets, {"core", "agents"}), do: 2, else: 0
    lines = min(length(widget_lines(model)), 5 + padding)

    panels =
      model
      |> panels()
      |> Enum.map(&YachTui.PanelView.height/1)
      |> Enum.sum()
      |> min(div(model.height, 2))

    case lines + panels do
      0 -> {0, 0}
      rows -> {rows + 1, panels}
    end
  end

  @doc "The widgets as `{source, key}` to lines pairs, ordered by source then key."
  @spec widgets(t()) :: [{{String.t(), String.t()}, [widget_line()]}]
  def widgets(model), do: Enum.sort_by(model.widgets, &elem(&1, 0))

  @doc """
  Every widget line but the panels as `{source, key, line}`, ordered by source
  then key. The core `agents` widget gets a blank line above and below.
  """
  @spec widget_lines(t()) :: [{String.t(), String.t(), widget_line()}]
  def widget_lines(model) do
    for {{source, key}, lines} <- widgets(model),
        not panel?(source, key),
        line <- pad(source, key, lines),
        do: {source, key, line}
  end

  @doc "The core `panel:<name>` widgets, ordered by name."
  @spec panels(t()) :: [map()]
  def panels(model) do
    for {{source, key}, [panel]} <- widgets(model), panel?(source, key), do: panel
  end

  defp panel?(source, key), do: source == "core" and String.starts_with?(key, "panel:")

  defp pad("core", "agents", lines), do: ["" | lines] ++ [""]
  defp pad(_source, _key, lines), do: lines

  @doc """
  The rectangles of the transcript and of the diff panel, which is `nil` when
  hidden. Together they fill the screen above the rows counted by `rows/1`;
  shared with `YachTui.View`.
  """
  @spec panes(t(), map()) :: %{transcript: Rect.t(), diff: Rect.t() | nil}
  def panes(model, rows) do
    height =
      max(model.height - 1 - rows.queue - rows.widgets - rows.input - rows.questions, 0)

    area = %Rect{x: 0, y: 0, width: model.width, height: height}
    side = if model.diff == [], do: nil, else: model.diff_side
    {transcript, diff} = dock(area, side)
    %{transcript: transcript, diff: diff}
  end

  # The panel takes two fifths of the area on its side.
  defp dock(%Rect{width: width} = area, side)
       when side in [:right, :left] and width >= @diff_min_width do
    panel = div(width * 2, 5)
    rest = width - panel

    case side do
      :right -> {%Rect{area | width: rest}, %Rect{area | x: rest, width: panel}}
      :left -> {%Rect{area | x: panel, width: rest}, %Rect{area | width: panel}}
    end
  end

  defp dock(%Rect{height: height} = area, side)
       when side in [:top, :bottom] and height >= @diff_min_height do
    panel = div(height * 2, 5)
    rest = height - panel

    case side do
      :bottom -> {%Rect{area | height: rest}, %Rect{area | y: rest, height: panel}}
      :top -> {%Rect{area | y: panel, height: rest}, %Rect{area | height: panel}}
    end
  end

  defp dock(area, _side), do: {area, nil}

  @doc """
  The area of the `/agents-view` grid: the whole screen above the inline
  question panel and the status line; shared with `YachTui.View`.
  """
  @spec agents_area(t(), map()) :: Rect.t()
  def agents_area(model, rows),
    do: %Rect{x: 0, y: 0, width: model.width, height: max(model.height - 1 - rows.questions, 0)}

  defp inside?(nil, _x, _y), do: false

  defp inside?(%Rect{} = r, x, y),
    do: x >= r.x and x < r.x + r.width and y >= r.y and y < r.y + r.height

  defp sync(m) do
    rows = rows(m)
    panes = panes(m, rows)
    # The rightmost column is reserved for the transcript scrollbar.
    size = {max(panes.transcript.width - 1, 0), panes.transcript.height}
    t = m.transcript

    m =
      if {t.width, t.viewport} == size,
        do: m,
        else: %{m | transcript: Transcript.resize(t, elem(size, 0), elem(size, 1))}

    m = %{m | queue_selected: min(m.queue_selected, max(length(m.queue) - 1, 0))}
    m = if m.focus == :queue and m.queue == [], do: %{m | focus: :input}, else: m
    m = if m.focus == :diff and panes.diff == nil, do: %{m | focus: :input}, else: m

    m =
      if m.agents_view,
        do: %{m | agents_view: AgentsView.resize(m.agents_view, agents_area(m, rows))},
        else: m

    vim_sync(m)
  end

  # Only the input takes text, so a pane reached by Tab is in normal mode, and
  # a visual selection ends with focus leaving the transcript or a mouse copy.
  defp vim_sync(%__MODULE__{vim: :insert, focus: focus} = m)
       when focus in [:transcript, :diff, :queue],
       do: %{m | vim: :normal}

  defp vim_sync(%__MODULE__{vim: visual} = m) when visual in @visual do
    if m.focus != :transcript or m.selection == nil, do: leave_visual(m), else: m
  end

  defp vim_sync(m), do: m

  defp transcript_width(m), do: max(panes(m, rows(m)).transcript.width - 1, 0)

  # Moves the diff by `delta` rows, stopping at its first and last page.
  defp scroll_diff(m, delta) do
    case panes(m, rows(m)).diff do
      nil ->
        m

      %Rect{height: height} ->
        last = max(DiffView.height(m.diff) - (height - 2), 0)
        %{m | diff_scroll: (m.diff_scroll + delta) |> min(last) |> max(0)}
    end
  end

  defp transcript(m, fun), do: %{m | transcript: fun.(m.transcript)}

  defp transcript_visible?(m),
    do: m.dialogs == [] and m.picker == nil and m.usage_view == nil and m.agents_view == nil

  defp scroll_transcript(m, delta),
    do: sync(%{m | transcript: Transcript.scroll(m.transcript, delta)})

  # The thumb spans the transcript rows, so a click maps its row to the same
  # fraction of the scrollable range.
  defp jump_to_row(m, y) do
    t = m.transcript
    rows = max(t.viewport - 1, 1)
    bottom = max(Transcript.total_height(t) - t.viewport, 0)
    offset = if t.viewport > 1, do: round(min(y, rows) * bottom / rows), else: bottom
    sync(%{m | transcript: Transcript.scroll_to(t, offset)})
  end

  # A changed tui.* setting can change how entries render, and heights are
  # memoized; it can also move or hide the diff panel.
  defp remeasure(m),
    do: transcript(%{m | diff_side: diff_side(), vim: vim_mode(m.vim)}, &Transcript.remeasure/1)

  defp vim_mode(mode) do
    cond do
      not Yach.Settings.get("tui.vim_mode") -> nil
      mode == nil -> :insert
      true -> mode
    end
  end

  defp diff_side do
    if Yach.Settings.get("tui.diff_panel"),
      do: String.to_existing_atom(Yach.Settings.get("tui.diff_panel_position"))
  end

  defp toggle_reasoning(m),
    do: transcript(m, &Transcript.set_reasoning(&1, not &1.reasoning?))

  defp add_queued(m, %{prompt_id: id, text: text}),
    do: %{m | queue: Enum.uniq_by(m.queue ++ [%{prompt_id: id, text: text}], & &1.prompt_id)}

  defp start_timer(%__MODULE__{timer: nil}), do: [{:timer, :start}]
  defp start_timer(_m), do: []

  defp stop_timer(%__MODULE__{timer: nil}), do: []
  defp stop_timer(_m), do: [{:timer, :stop}]

  defp notice(m, text), do: %{m | notice: text}

  defp set_model(m, model),
    do: %{m | model_name: model, usage: Usage.set_model(m.usage, model)}

  defp say(m, text), do: transcript(m, &Transcript.notice(&1, text))

  defp message(error) when is_exception(error), do: Exception.message(error)
  defp message(error), do: inspect(error)

  defp short(id), do: String.slice(id, 0, 8)

  defp warn_left(%__MODULE__{left_running: 0} = m), do: m

  defp warn_left(%__MODULE__{left_running: count} = m) do
    agents = if count == 1, do: "1 agent", else: "#{count} agents"

    text =
      "#{agents} still running in the previous team; their questions will fail until you return"

    say(%{m | left_running: 0}, text)
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp auth_command(%{id: id} = server) do
    case {server.status, Map.get(server, :auth)} do
      {_status, nil} ->
        []

      {status, auth} when status == :needs_auth or auth == :signed_out ->
        [{:command, "mcp", "login " <> id}, {:open_picker, :mcp}]

      {_status, :signed_in} ->
        [{:command, "mcp", "logout " <> id}, {:open_picker, :mcp}]
    end
  end
end
