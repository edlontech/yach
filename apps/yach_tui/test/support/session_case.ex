defmodule YachTui.SessionCase do
  @moduledoc "Runs a real session against the SQL sandbox with a Mimic-scripted provider."
  use ExUnit.CaseTemplate

  using do
    quote do
      import YachTui.SessionCase
    end
  end

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Yach.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Yach.Repo, {:shared, self()})
    Mimic.set_mimic_global()
    Mimic.stub(YachTui.Alert, :send, fn _title, _body -> :ok end)
    :ok
  end

  @doc "Starts a session that is stopped when the test exits."
  def start_session(opts \\ []) do
    {:ok, id} = Yach.Sessions.start(Keyword.merge([model: "fake:m"], opts))
    ExUnit.Callbacks.on_exit(fn -> Yach.Sessions.stop(id) end)
    id
  end

  @doc "Builds a successful provider response with optional tool calls."
  def response(model, messages, text, calls \\ []) do
    assistant = %Sycophant.Message{role: :assistant, content: text, tool_calls: calls}

    {:ok,
     %Sycophant.Response{
       model: model,
       text: text,
       tool_calls: calls,
       finish_reason: if(calls == [], do: :stop, else: :tool_use),
       usage: %Sycophant.Usage{input_tokens: 1, output_tokens: 1},
       context: %Sycophant.Context{messages: messages ++ [assistant]}
     }}
  end
end
