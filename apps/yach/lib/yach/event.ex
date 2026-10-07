defmodule Yach.Event do
  @moduledoc """
  Plain-data event delivered to clients of a session.

  `:turn_started` has `%{turn_id: String.t()}`; `:turn_finished` adds
  `outcome: :completed | :error | :cancelled`. `:text_delta` and
  `:reasoning_delta` have `%{text: String.t()}`. `:message` has
  `%{message: Yach.Store.Message.t()}` (the persisted row).
  `:tool_call_started` has `%{tool_call: Sycophant.ToolCall.t()}` and
  `:tool_call_finished` adds `result: {:ok, String.t()} | {:error, Exception.t()}`.
  `:error` has `%{error: Exception.t()}`.

  `:status_changed` has `%{status: :idle | :generating | :running_tools}` and is
  broadcast on every state entry, so it trails the events emitted by the
  handler that caused the transition. `:session_started` has
  `%{recovered: boolean(), repaired_orphans: non_neg_integer()}` and is
  broadcast whenever the session server starts, including restarts under an
  attached client.

  `:prompt_queued` has `%{prompt_id: String.t(), text: String.t()}`.
  `:prompt_dequeued` has `%{prompt_id: String.t(), reason: :started | :removed}`.
  `:model_changed` has `%{model: String.t()}` after `Yach.Session.set_model/2`.
  """

  defstruct [:session_id, :type, :data]

  @type type ::
          :turn_started
          | :text_delta
          | :reasoning_delta
          | :message
          | :tool_call_started
          | :tool_call_finished
          | :turn_finished
          | :error
          | :status_changed
          | :session_started
          | :prompt_queued
          | :prompt_dequeued
          | :model_changed
  @type t :: %__MODULE__{session_id: String.t(), type: type(), data: map()}
end
