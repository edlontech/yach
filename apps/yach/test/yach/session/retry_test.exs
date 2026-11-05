defmodule Yach.Session.RetryTest do
  use Yach.DataCase

  alias Sycophant.Error.Provider.AuthenticationFailed
  alias Sycophant.Error.Provider.RateLimited
  alias Yach.Error.Provider.RequestFailed
  alias Yach.Session
  alias Yach.Sessions

  setup do
    Mimic.set_mimic_global()
    Yach.SettingsHelper.put_settings([{"model.retries", "3"}])
    :ok
  end

  test "a transient error is retried and the turn completes" do
    {:ok, calls} = Agent.start_link(fn -> 0 end)

    Mimic.stub(Sycophant, :generate_text, fn model, messages, opts ->
      case Agent.get_and_update(calls, &{&1, &1 + 1}) do
        0 ->
          opts[:stream].(%Sycophant.StreamChunk{type: :text_delta, data: "partial"})
          {:error, %RateLimited{retry_after: 0}}

        _ ->
          response(model, messages, "ok")
      end
    end)

    id = start_session()
    assert :ok = Session.prompt(id, "hi")

    assert_receive %Yach.Event{
      type: :model_retry,
      data: %{error: %RequestFailed{cause: %RateLimited{}}, attempt: 1, max: 3, delay: 0}
    }

    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}
    refute_received %Yach.Event{type: :error}
    assert [_user, %{message: %{content: "ok"}}] = Session.history(id)
  end

  test "the turn fails once every retry is spent" do
    Mimic.stub(Sycophant, :generate_text, fn _model, _messages, _opts ->
      {:error, %RateLimited{retry_after: 0}}
    end)

    id = start_session()
    assert :ok = Session.prompt(id, "hi")

    for attempt <- 1..3,
        do: assert_receive(%Yach.Event{type: :model_retry, data: %{attempt: ^attempt}})

    assert_receive %Yach.Event{type: :error, data: %{error: %RequestFailed{}}}
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :error}}
    refute_received %Yach.Event{type: :model_retry}
  end

  test "a permanent error is not retried" do
    Mimic.stub(Sycophant, :generate_text, fn _model, _messages, _opts ->
      {:error, %AuthenticationFailed{status: 401}}
    end)

    id = start_session()
    assert :ok = Session.prompt(id, "hi")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :error}}
    refute_received %Yach.Event{type: :model_retry}
  end

  test "cancel during the retry wait ends the turn" do
    Mimic.stub(Sycophant, :generate_text, fn _model, _messages, _opts ->
      {:error, %RateLimited{retry_after: 30}}
    end)

    id = start_session()
    assert :ok = Session.prompt(id, "hi")
    assert_receive %Yach.Event{type: :model_retry, data: %{delay: 30_000}}
    assert :ok = Session.cancel(id)
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :cancelled}}
    assert :idle = Session.status(id)
  end

  defp start_session do
    {:ok, id} = Sessions.start(model: "fake:m")
    on_exit(fn -> Sessions.stop(id) end)
    Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)
    id
  end

  defp response(model, messages, text) do
    assistant = %Sycophant.Message{role: :assistant, content: text, tool_calls: []}

    {:ok,
     %Sycophant.Response{
       model: model,
       text: text,
       finish_reason: :stop,
       usage: %Sycophant.Usage{input_tokens: 1, output_tokens: 1},
       context: %Sycophant.Context{messages: messages ++ [assistant]}
     }}
  end
end
