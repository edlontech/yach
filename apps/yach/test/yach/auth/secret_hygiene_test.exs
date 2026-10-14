defmodule Yach.Auth.SecretHygieneTest do
  use Yach.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Sycophant.OAuth.Credential
  alias Sycophant.OAuth.OpenAI
  alias Yach.Auth.Store
  alias Yach.Session
  alias Yach.Sessions

  @yach_events for(
                 prefix <- [
                   [:yach, :model_request],
                   [:yach, :hook],
                   [:yach, :plugin],
                   [:yach, :tool_call],
                   [:yach, :compaction],
                   [:yach, :command],
                   [:yach, :mcp, :call]
                 ],
                 suffix <- [:start, :stop, :exception],
                 do: prefix ++ [suffix]
               ) ++
                 [
                   [:yach, :session, :start],
                   [:yach, :session, :stop],
                   [:yach, :turn, :start],
                   [:yach, :turn, :stop],
                   [:yach, :plugin, :status],
                   [:yach, :mcp, :catalog, :refresh],
                   [:yach, :mcp, :elicitation]
                 ]

  defmodule RecordPayload do
    @moduledoc false
    def call("before_model_request", payload, _ctx) do
      send(:secret_hygiene_test, {:model_payload, payload})
      :ok
    end
  end

  setup {Mimic, :verify_on_exit!}

  setup do
    Mimic.set_mimic_global()
    previous = Application.fetch_env!(:yach, :auth_dir)

    dir =
      Path.join(System.tmp_dir!(), "yach_secret_hygiene_#{System.unique_integer([:positive])}")

    Application.put_env(:yach, :auth_dir, dir)
    Process.register(self(), :secret_hygiene_test)

    on_exit(fn ->
      Application.put_env(:yach, :auth_dir, previous)
      File.rm_rf!(dir)
    end)

    :ok
  end

  test "a chatgpt: turn that refreshes the token never exposes it" do
    sentinel = "sentinel-#{Ecto.UUID.generate()}"
    stale = credential(sentinel <> "-stale", 60)
    rotated = credential(sentinel <> "-access", 3600)

    :ok =
      Store.write("openai_chatgpt", %{
        host_id: "urn:uuid:6ef37cc8-06fc-45fd-b311-df3a016e4fad",
        client_id: "oaiapp_client",
        email: "owner@example.com",
        id_token: sentinel <> "-record-id",
        credential: stale
      })

    Mimic.expect(OpenAI, :refresh, fn ^stale -> {:ok, rotated} end)
    stub_snapshot()

    Mimic.expect(Sycophant, :generate_text, fn model, messages, opts ->
      assert model == "openai:gpt-4o-mini"
      assert opts[:credentials] == %{access_token: sentinel <> "-access"}
      opts[:stream].(%Sycophant.StreamChunk{type: :text_delta, data: "hello"})
      opts[:stream].(%Sycophant.StreamChunk{type: :done})
      assistant = Sycophant.Message.assistant("hello")

      {:ok,
       %Sycophant.Response{
         model: model,
         text: "hello",
         finish_reason: :stop,
         usage: %Sycophant.Usage{input_tokens: 1, output_tokens: 1},
         context: %Sycophant.Context{messages: messages ++ [assistant]}
       }}
    end)

    handler = "secret-hygiene-#{System.unique_integer([:positive])}"
    names = @yach_events ++ Sycophant.Telemetry.events()
    :ok = :telemetry.attach_many(handler, names, &__MODULE__.forward_telemetry/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    {id, log} =
      with_log(fn ->
        {:ok, id} = Sessions.start(model: "chatgpt:gpt-4o-mini")
        on_exit(fn -> Sessions.stop(id) end)
        :ok = Session.subscribe(id)
        :ok = Session.prompt(id, "hi")
        assert_receive %Yach.Event{type: :turn_finished, data: %{outcome: :completed}}, 5_000
        id
      end)

    assert {:ok, %{credential: ^rotated}} = Store.read("openai_chatgpt")
    assert_received {:model_payload, payload}

    rows =
      Yach.Repo.all(from m in Yach.Store.Message, where: m.session_id == ^id)

    assert length(rows) == 2

    events = drain(:event)
    telemetry = drain(:telemetry)
    assert Enum.any?(events, &(&1.type == :text_delta))
    assert Enum.any?(telemetry, &match?({[:yach, :model_request, :stop], _}, &1))

    refute log =~ sentinel
    refute exposed?(rows, sentinel)
    refute exposed?(events, sentinel)
    refute exposed?(payload, sentinel)
    refute exposed?(Enum.map(telemetry, &elem(&1, 1)), sentinel)
  end

  def forward_telemetry(event, _measurements, metadata, owner),
    do: send(owner, {:telemetry, event, metadata})

  defp exposed?(term, sentinel) do
    inspect(term, limit: :infinity, printable_limit: :infinity) =~ sentinel or
      inspect(term, structs: false, limit: :infinity, printable_limit: :infinity) =~ sentinel
  end

  defp drain(kind, acc \\ []) do
    receive do
      %Yach.Event{} = event when kind == :event ->
        drain(kind, [event | acc])

      {:telemetry, event, metadata} when kind == :telemetry ->
        drain(kind, [{event, metadata} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp stub_snapshot do
    hook = %{
      plugin_id: "test",
      hook_id: "record",
      event: "before_model_request",
      timeout: 1_000,
      node: :local,
      module: RecordPayload
    }

    Mimic.stub(Yach.Plugins, :snapshot, fn _cwd ->
      {:ok,
       %{
         scope_keys: ["global"],
         safety: false,
         hooks: [hook],
         tools: Yach.Tool.Registry.list(),
         commands: []
       }}
    end)
  end

  defp credential(access_token, expires_in) do
    %Credential{
      access_token: access_token,
      refresh_token: access_token <> "-refresh",
      id_token: access_token <> "-id",
      token_type: "Bearer",
      client_id: "oaiapp_client",
      issuer: "https://auth.openai.com",
      subject: "owner",
      email: "owner@example.com",
      scopes: ["chatgpt.tokens.use.direct"],
      expires_at: DateTime.add(DateTime.utc_now(:second), expires_in),
      obtained_at: DateTime.utc_now(:second)
    }
  end
end
