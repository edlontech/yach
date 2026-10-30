defmodule Yach.Session.CommandTest do
  use Yach.DataCase

  alias Yach.Command.Entry
  alias Yach.Error.Command.Crashed
  alias Yach.Error.Command.Failed
  alias Yach.Error.Command.Timeout
  alias Yach.Error.Command.UnknownCommand
  alias Yach.Session
  alias Yach.Sessions

  @fixtures ["echo", "boom", "fail", "weird", "slow", "speak"]

  setup do
    Mimic.set_mimic_global()
    owner = self()
    await_free(@fixtures)

    register("echo", fn args, ctx ->
      send(owner, {:echo, args, ctx})
      :ok
    end)

    register("boom", fn _args, _ctx -> raise "boom" end)
    register("fail", fn _args, _ctx -> {:error, "x"} end)
    register("weird", fn _args, _ctx -> :nonsense end)

    register("slow", fn _args, _ctx ->
      send(owner, {:slow, self()})
      Process.sleep(500)
      :ok
    end)

    register("speak", fn _args, ctx ->
      Yach.UI.notify(ctx, "hi")
      Yach.UI.segment(ctx, "s", "busy")
      :ok
    end)

    :ok
  end

  test "an unregistered name is rejected synchronously" do
    id = start_session()
    assert {:error, %UnknownCommand{name: "nope"}} = Session.command(id, "nope", "")
    refute_receive %Yach.Event{type: :command_finished}, 100
  end

  test "a command runs with the session context and reports completion" do
    id = start_session()
    %{cwd: cwd} = Session.info(id)

    assert :ok = Session.command(id, "echo", "a b")
    assert_receive {:echo, "a b", %{session_id: ^id, cwd: ^cwd, model: "fake:m"}}
    assert_receive %Yach.Event{type: :command_finished, data: %{name: "echo", result: :ok}}
  end

  test "crashes, error returns and bad returns become failed outcomes" do
    id = start_session()

    ExUnit.CaptureLog.capture_log(fn ->
      assert :ok = Session.command(id, "boom", "")

      assert_receive %Yach.Event{
        type: :command_finished,
        data: %{name: "boom", result: {:error, %Crashed{name: "boom"}}}
      }
    end)

    assert :idle = Session.status(id)
    assert_prompt_works(id)

    assert :ok = Session.command(id, "fail", "")

    assert_receive %Yach.Event{
      type: :command_finished,
      data: %{name: "fail", result: {:error, %Failed{name: "fail", reason: "x"}}}
    }

    assert :idle = Session.status(id)
    assert_prompt_works(id)

    assert :ok = Session.command(id, "weird", "")

    assert_receive %Yach.Event{
      type: :command_finished,
      data: %{name: "weird", result: {:error, %Failed{reason: {:bad_return, :nonsense}}}}
    }

    assert :idle = Session.status(id)
    assert_prompt_works(id)
  end

  test "a command past the timeout is killed and reported" do
    id = start_session(command_timeout: 50)

    assert :ok = Session.command(id, "slow", "")
    assert_receive {:slow, pid}

    assert_receive %Yach.Event{
      type: :command_finished,
      data: %{name: "slow", result: {:error, %Timeout{name: "slow", timeout: 50}}}
    }

    refute Process.alive?(pid)
    assert :idle = Session.status(id)
    assert_prompt_works(id)
  end

  test "Yach.UI calls reach clients as events before the command finishes" do
    id = start_session()

    assert :ok = Session.command(id, "speak", "")

    assert [
             {:ui_notify, %{text: "hi"}},
             {:ui_segment, %{source: "core", key: "s", segment: %{text: "busy"}}},
             {:command_finished, %{name: "speak", result: :ok}}
           ] = events_until(:command_finished)
  end

  test "Yach.UI is fire-and-forget when the session is gone" do
    assert :ok = Yach.UI.notify(%{session_id: "missing"}, "x")
    assert :ok = Yach.UI.segment(%{session_id: "missing"}, "k", nil)
  end

  test "commands during a streaming turn leave the turn untouched" do
    Mimic.expect(Sycophant, :generate_text, fn model, messages, opts ->
      opts[:stream].(%Sycophant.StreamChunk{type: :text_delta, data: "hello"})
      receive do: (:finish_stream -> :ok)
      opts[:stream].(%Sycophant.StreamChunk{type: :done})
      response(model, messages, "hello")
    end)

    id = start_session(command_timeout: 50)
    assert :ok = Session.prompt(id, "hi")
    assert_receive %Yach.Event{type: :text_delta, data: %{text: "hello"}}
    assert :generating = Session.status(id)

    assert :ok = Session.command(id, "echo", "")
    assert_receive %Yach.Event{type: :command_finished, data: %{name: "echo", result: :ok}}

    ExUnit.CaptureLog.capture_log(fn ->
      assert :ok = Session.command(id, "boom", "")

      assert_receive %Yach.Event{
        type: :command_finished,
        data: %{name: "boom", result: {:error, %Crashed{}}}
      }
    end)

    assert :ok = Session.command(id, "slow", "")

    assert_receive %Yach.Event{
      type: :command_finished,
      data: %{name: "slow", result: {:error, %Timeout{}}}
    }

    assert :generating = Session.status(id)

    send(request_pid(id), :finish_stream)
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000

    assert %{message: %{role: :assistant, content: "hello"}} = List.last(Session.history(id))
  end

  defp await_free(names) do
    Enum.each(names, &await_free_name/1)
  end

  defp await_free_name(name) do
    free = fn -> Yach.Command.Registry.lookup(name) == :error end

    unless eventually(free),
      do: flunk("command #{name} is still registered by a previous test")
  end

  defp eventually(check, attempts \\ 50) do
    cond do
      check.() -> true
      attempts == 0 -> false
      true -> Process.sleep(10) && eventually(check, attempts - 1)
    end
  end

  defp register(name, fun) do
    :ok =
      Yach.Command.Registry.register(%Entry{
        name: name,
        description: name,
        dispatch: {__MODULE__, :dispatch, [fun]}
      })
  end

  @doc false
  def dispatch(fun, args, ctx), do: fun.(args, ctx)

  defp events_until(type) do
    receive do
      %Yach.Event{type: ^type, data: data} ->
        [{type, data}]

      %Yach.Event{type: other, data: data} when other in [:ui_notify, :ui_segment] ->
        [{other, data} | events_until(type)]

      %Yach.Event{} ->
        events_until(type)
    after
      1_000 -> [:timeout]
    end
  end

  defp assert_prompt_works(id) do
    Mimic.expect(Sycophant, :generate_text, fn model, messages, opts ->
      opts[:stream].(%Sycophant.StreamChunk{type: :done})
      response(model, messages, "ok")
    end)

    assert :ok = Session.prompt(id, "after")
    assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 1_000
  end

  defp request_pid(id) do
    {_state, data} = {:server, id} |> Yach.Session.Registry.whereis() |> :sys.get_state()
    data.request_pid
  end

  defp response(model, messages, text) do
    assistant = %Sycophant.Message{role: :assistant, content: text}

    {:ok,
     %Sycophant.Response{
       model: model,
       text: text,
       tool_calls: [],
       finish_reason: :stop,
       usage: %Sycophant.Usage{input_tokens: 1, output_tokens: 1},
       context: %Sycophant.Context{messages: messages ++ [assistant]}
     }}
  end

  defp start_session(opts \\ []) do
    {:ok, id} = Sessions.start(Keyword.merge([model: "fake:m"], opts))
    on_exit(fn -> Sessions.stop(id) end)
    Session.subscribe(id)
    on_exit(fn -> Session.unsubscribe(id) end)
    id
  end
end
