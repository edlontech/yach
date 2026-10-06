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
  @type t :: %__MODULE__{session_id: String.t(), type: type(), data: map()}
end
