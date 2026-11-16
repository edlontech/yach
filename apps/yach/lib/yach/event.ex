defmodule Yach.Event do
  @moduledoc """
  Plain-data event delivered to clients of a session.

  `:turn_started` has `%{turn_id: String.t()}`; `:turn_finished` adds
  `outcome: :completed | :error | :cancelled | :budget_exhausted`, the last
  when an agent's turn ends on its final `max_turns` step, and
  `head_message_id: String.t() | nil`, the branch head as the turn ended
  (a queued prompt can move it before subscribers read it). `:text_delta` and
  `:reasoning_delta` have `%{text: String.t()}`. `:message` has
  `%{message: Yach.Store.Message.t()}` (the persisted row).
  `:tool_call_started` has `%{tool_call: Sycophant.ToolCall.t()}` and
  `:tool_call_finished` adds `result: {:ok, String.t()} | {:error, Exception.t()}`.
  `:tool_call_prepared` has `%{tool_call_id: String.t(), name: String.t(),
  arguments: map()}` once the hook chain approves a call; `name` is the tool
  that runs (the inner `<server>__<tool>` for an `mcp` proxy call),
  `arguments` are the effective arguments it runs with, and it precedes the
  call's `:tool_call_finished`.
  `:error` has `%{error: Exception.t()}`.
  `:model_retry` has `%{error: Exception.t(), attempt: pos_integer(), max:
  pos_integer(), delay: non_neg_integer()}` when a model request failed with a
  transient error and is retried after `delay` milliseconds; up to
  `model.retries` attempts run before the failure ends the turn with `:error`.
  Text streamed by the failed attempt is discarded.

  `:status_changed` has `%{status: :idle | :generating | :compacting | :running_tools}` and is
  broadcast on every state entry, so it trails the events emitted by the
  handler that caused the transition. `:session_started` has
  `%{recovered: boolean(), repaired_orphans: non_neg_integer()}` and is
  broadcast whenever the session server starts, including restarts under an
  attached client.

  `:prompt_queued` has `%{prompt_id: String.t(), text: String.t()}`.
  `:prompt_dequeued` has `%{prompt_id: String.t(), reason: :started | :removed}`.
  `:model_changed` has `%{model: String.t()}` after `Yach.Session.set_model/2`.
  `:mode_changed` has `%{mode: :ask | :auto | :yolo}` after `Yach.Session.set_mode/2`.
  `:effort_changed` has `%{effort: Yach.Session.reasoning_effort() | nil}` after
  `Yach.Session.set_effort/2`.

  `:command_finished` has `%{name: String.t(), result: :ok | {:error, Exception.t()}}`
  once a command started by `Yach.Session.command/3` ends, times out or crashes.
  `:ui_notify` has `%{text: String.t()}` and comes from a `Yach.UI.notify/2`
  call made by a tool, command, hook or listener.

  `:ui_request` has `%{request_id: reference(), client_id: String.t(), kind: :confirm |
  :input | :select, prompt: String.t(), source: String.t()}` and is addressed to one
  attached client, which answers with `Yach.Session.ui_reply/3` (`{:ok, boolean()}` for a
  confirm, `{:ok, String.t()}` for an input, `{:ok, [String.t()]}` for a select). A
  select also carries `options: [%{label: String.t(), description: String.t() | nil}]`
  and `multi: boolean()`; `:ui_request_closed` has
  `%{request_id: reference()}` once a request is answered, timed out or
  cancelled. `:ui_widget` has `%{source: String.t(), key: String.t(),
  lines: [String.t() | map()] | nil}`; `nil` removes the widget, and the core
  `agents` and `panel:<name>` widgets send maps (see `YachTui.Model.widget_line`). `:ui_segment` has
  `%{source: String.t(), key: String.t(), segment: Yach.UI.segment() | nil}`;
  `nil` removes the status-line segment.

  `:vcs_changed` has `%{vcs: Yach.VCS.t()}` when a poll finds the Git or
  Jujutsu snapshot different from the last one published.

  `:plugins_changed` has no data and follows any change of plugin status,
  so a client showing `Yach.Plugins.list/1` can read it again.

  `:skill_loaded` has `%{name: String.t(), path: Path.t(), source: :model | :user}`
  and is broadcast when the model finishes reading a listed `SKILL.md`, or when
  an armed skill is applied to a starting turn.

  `:compaction_started` has `%{reason: :auto | :manual | :overflow}`.
  `:compaction_finished` has `reason` (as above), `outcome` (`:ok`,
  `:cancelled` or `{:error, Exception.t()}`) and `tokens_before`
  (`non_neg_integer() | nil`). A successful compaction's marker
  row arrives as a `:message` event before `:compaction_finished`.
  """

  defstruct [:session_id, :type, :data]

  @type type ::
          :turn_started
          | :text_delta
          | :reasoning_delta
          | :message
          | :tool_call_started
          | :tool_call_prepared
          | :tool_call_finished
          | :turn_finished
          | :error
          | :model_retry
          | :status_changed
          | :session_started
          | :prompt_queued
          | :prompt_dequeued
          | :model_changed
          | :mode_changed
          | :effort_changed
          | :command_finished
          | :ui_notify
          | :ui_request
          | :ui_request_closed
          | :ui_widget
          | :ui_segment
          | :vcs_changed
          | :plugins_changed
          | :skill_loaded
          | :compaction_started
          | :compaction_finished
  @type t :: %__MODULE__{session_id: String.t(), type: type(), data: map()}
end
