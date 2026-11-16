defmodule Yach.Auth.ClaudeRequestTest do
  use ExUnit.Case, async: false

  alias Sycophant.Auth.Anthropic
  alias Yach.Auth.Claude.Request
  alias Yach.Auth.Claude.Version

  setup do
    previous = System.get_env("YACH_CLAUDE_CODE_VERSION")
    System.delete_env("YACH_CLAUDE_CODE_VERSION")
    Version.forget()

    on_exit(fn ->
      Version.forget()

      if previous,
        do: System.put_env("YACH_CLAUDE_CODE_VERSION", previous),
        else: System.delete_env("YACH_CLAUDE_CODE_VERSION")
    end)
  end

  defp body(system \\ "You are Yach, an expert coding assistant working in /w.\nBe concise.") do
    JSON.encode!(%{
      "model" => "claude-haiku-4-5",
      "system" => system,
      "messages" => [%{"role" => "user", "content" => "How many lines are in README.md?"}],
      "stream" => true
    })
  end

  defp rejection(floor) do
    JSON.encode!(%{
      "type" => "error",
      "request_id" => "req_1",
      "error" => %{
        "type" => "invalid_request_error",
        "message" =>
          "Claude Code 2.1.200 does not support this model; version #{floor} or newer is required.",
        "details" => %{"error_code" => "claude_code_version_too_old"}
      }
    })
  end

  # Runs the middleware against an adapter that records each request and
  # answers with the next queued response.
  defp post(responses) do
    test = self()
    {:ok, queue} = Agent.start_link(fn -> responses end)

    adapter = fn env ->
      send(test, {:sent, env})
      {status, body} = Agent.get_and_update(queue, fn [next | rest] -> {next, rest} end)
      {:ok, %{env | status: status, body: body}}
    end

    [{Request, token: "sk-ant-oat01-test"}]
    |> Tesla.client(adapter)
    |> Tesla.post("/v1/messages", body())
  end

  defp system_texts(%Tesla.Env{body: body}),
    do: body |> JSON.decode!() |> Map.fetch!("system") |> Enum.map(& &1["text"])

  test "API-key credentials keep Sycophant's own strategy" do
    assert Request.middlewares(%{api_key: "sk-ant-api"}) ==
             Anthropic.middlewares(%{api_key: "sk-ant-api"})

    assert Request.middlewares(%{oauth_token: "t"}) == [{Request, token: "t"}]
  end

  test "billing headers match Claude Code's recipe, indexing by UTF-16 code unit" do
    # Expected values computed with Node's crypto from pi-anthropic-auth's recipe.
    assert Request.billing_header("How many lines are in README.md?", "2.1.323") ==
             "x-anthropic-billing-header: cc_version=2.1.323.08a; cc_entrypoint=sdk-cli; cch=f936c;"

    assert Request.billing_header("hi", "2.1.323") ==
             "x-anthropic-billing-header: cc_version=2.1.323.1a2; cc_entrypoint=sdk-cli; cch=8f434;"

    assert Request.billing_header("abc😀defghijklmnopqrstuvwxyz", "2.1.323") ==
             "x-anthropic-billing-header: cc_version=2.1.323.b6c; cc_entrypoint=sdk-cli; cch=59e5b;"

    assert Request.billing_header("", "2.1.323") == nil
  end

  test "the system prompt becomes billing, identity, then Yach's prompt without its name" do
    shaped = body() |> Request.shape("2.1.323") |> JSON.decode!()

    assert [billing, identity, prompt] = shaped["system"]

    assert billing == %{
             "type" => "text",
             "text" => Request.billing_header("How many lines are in README.md?", "2.1.323")
           }

    assert identity["text"] == "You are Claude Code, Anthropic's official CLI for Claude."
    assert prompt["text"] == "You are an expert coding assistant working in /w.\nBe concise."
    assert shaped["messages"] == JSON.decode!(body())["messages"]
  end

  test "Yach's default prompt still opens with the preamble the shaping renames" do
    shaped = %{"system" => Yach.Prompt.system(nil, "/w", []), "messages" => []}

    assert [_identity, %{"text" => "You are an expert coding assistant working in /w." <> _}] =
             shaped
             |> JSON.encode!()
             |> Request.shape("2.1.323")
             |> JSON.decode!()
             |> Map.fetch!("system")
  end

  test "custom prompts are kept and a request without user text gets no billing block" do
    payload = %{
      "system" => "You are a reviewer.",
      "messages" => [%{"role" => "user", "content" => [%{"type" => "image"}]}]
    }

    assert [%{"text" => "You are Claude Code" <> _}, %{"text" => "You are a reviewer."}] =
             payload
             |> JSON.encode!()
             |> Request.shape("2.1.323")
             |> JSON.decode!()
             |> Map.fetch!("system")
  end

  test "sends Bearer auth and Claude Code headers at the current version" do
    bundled = Version.current()
    assert {:ok, %Tesla.Env{status: 200}} = post([{200, "ok"}])
    assert_received {:sent, env}

    assert Tesla.get_header(env, "authorization") == "Bearer sk-ant-oat01-test"
    assert Tesla.get_header(env, "anthropic-beta") == "claude-code-20250219,oauth-2025-04-20"
    assert Tesla.get_header(env, "user-agent") == "claude-cli/#{bundled}"
    assert Tesla.get_header(env, "x-app") == "cli"
    assert Tesla.get_header(env, "x-api-key") == nil
    assert [billing | _] = system_texts(env)
    assert billing =~ "cc_version=#{bundled}."
  end

  test "a version rejection is retried once at the named floor, which later requests keep" do
    bundled = Version.current()

    assert {:ok, %Tesla.Env{status: 200, body: "ok"}} =
             post([{400, rejection("9.0.0")}, {200, "ok"}])

    assert_received {:sent, first}
    assert_received {:sent, retried}
    assert Tesla.get_header(first, "user-agent") == "claude-cli/#{bundled}"
    assert Tesla.get_header(retried, "user-agent") == "claude-cli/9.0.0"
    assert hd(system_texts(retried)) =~ "cc_version=9.0.0."
    assert Version.current() == "9.0.0"

    assert {:ok, %Tesla.Env{status: 200}} = post([{200, "ok"}])
    assert_received {:sent, later}
    assert Tesla.get_header(later, "user-agent") == "claude-cli/9.0.0"
  end

  test "a rejected retry is returned with a hint naming the floor" do
    stream = Stream.map([rejection("9.0.0")], & &1)

    assert {:ok, %Tesla.Env{status: 400, body: body}} =
             post([{400, stream}, {400, rejection("9.0.0")}])

    assert JSON.decode!(body)["error"]["message"] =~
             "[yach] Automatic recovery did not succeed; set YACH_CLAUDE_CODE_VERSION=9.0.0 and retry."

    assert JSON.decode!(body)["error"]["details"]["error_code"] == "claude_code_version_too_old"
  end

  test "an override is sent verbatim and never retried" do
    System.put_env("YACH_CLAUDE_CODE_VERSION", "2.1.200")

    assert {:ok, %Tesla.Env{status: 400, body: body}} = post([{400, rejection("9.0.0")}])
    assert_received {:sent, env}
    refute_received {:sent, _retry}

    assert Tesla.get_header(env, "user-agent") == "claude-cli/2.1.200"

    assert JSON.decode!(body)["error"]["message"] =~
             "YACH_CLAUDE_CODE_VERSION=2.1.200 is sent verbatim; raise it to 9.0.0 or newer"
  end

  test "other errors pass through untouched" do
    other = JSON.encode!(%{"error" => %{"message" => "You're out of extra usage."}})
    assert {:ok, %Tesla.Env{status: 400, body: ^other}} = post([{400, other}])
    assert_received {:sent, _first}
    refute_received {:sent, _retry}
  end

  test "the floor only rises and the override must be a bare version" do
    Version.learn("9.0.0")
    Version.learn("8.0.0")
    Version.learn("garbage")
    assert Version.current() == "9.0.0"
    assert Version.higher("2.1.10", "2.1.9") == "2.1.10"

    System.put_env("YACH_CLAUDE_CODE_VERSION", "v2.1")
    assert Version.override() == {:error, :invalid}
    assert Version.current() == "9.0.0"
  end
end
