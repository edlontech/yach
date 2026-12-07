defmodule Yach.A2A.OAuthTest do
  use Yach.DataCase, async: false
  use Mimic

  @moduletag :tmp_dir
  @moduletag :capture_log

  alias Yach.A2A.Client
  alias Yach.A2A.Directory
  alias Yach.A2A.OAuth
  alias Yach.Commands.A2A, as: Command
  alias Yach.MCP.OAuth.Store
  alias Yach.Test.A2AAgent
  alias Yach.Tools.A2A, as: Tool

  setup :set_mimic_global

  @resource "https://agent.example.com/rpc"

  defp declaration(url, overrides \\ %{}) do
    Map.merge(
      %{
        id: "secure",
        url: url,
        headers: %{},
        confirm: :send,
        oauth: %{client_id: nil, client_secret: nil},
        cross_origin: false,
        call_timeout: 120_000
      },
      overrides
    )
  end

  defp card(schemes, requirements),
    do: %{
      "name" => "A",
      "securitySchemes" => schemes,
      "securityRequirements" => Enum.map(requirements, &%{"schemes" => &1})
    }

  describe "metadata/2" do
    test "an authorization-code flow gives the endpoints, the scopes and no indicator" do
      card =
        card(
          %{
            "key" => %{"apiKeySecurityScheme" => %{"name" => "x"}},
            "login" => %{
              "oauth2SecurityScheme" => %{
                "flows" => %{
                  "authorizationCode" => %{
                    "authorizationUrl" => "https://auth.example.com/authorize",
                    "tokenUrl" => "https://auth.example.com/token",
                    "scopes" => %{}
                  }
                }
              }
            }
          },
          [%{"key" => %{"list" => []}}, %{"login" => %{"list" => ["a", "b"]}}]
        )

      assert {:ok, metadata} = OAuth.metadata(card, @resource)
      assert metadata.mcp_url == @resource
      assert metadata.resource == nil
      assert metadata.authorization_endpoint == "https://auth.example.com/authorize"
      assert metadata.token_endpoint == "https://auth.example.com/token"
      assert metadata.authorization_server == "https://auth.example.com"
      assert metadata.registration_endpoint == nil
      assert metadata.scopes_supported == ["a", "b"]
    end

    test "oauth2MetadataUrl and OpenID Connect discovery are fetched" do
      agent = A2AAgent.start!(fn _ -> :hang end, oauth: true)
      discovery = agent.url <> "/.well-known/oauth-authorization-server"

      {:ok, card} = Client.card(agent.url, [])
      assert {:ok, %{registration_endpoint: registration}} = OAuth.metadata(card, @resource)
      assert registration == agent.url <> "/register"

      oidc =
        card(%{"g" => %{"openIdConnectSecurityScheme" => %{"openIdConnectUrl" => discovery}}}, [
          %{"g" => %{"list" => ["openid"]}}
        ])

      assert {:ok, metadata} = OAuth.metadata(oidc, @resource)
      assert metadata.authorization_endpoint == agent.url <> "/authorize"
      assert metadata.scopes_supported == ["openid"]
    end

    test "an incomplete flow is skipped and plain-http endpoints are refused" do
      flow = fn token ->
        %{
          "oauth2SecurityScheme" => %{
            "flows" => %{
              "authorizationCode" => %{
                "authorizationUrl" => "https://a/authorize",
                "tokenUrl" => token
              }
            }
          }
        }
      end

      card =
        card(
          %{
            "broken" => %{"oauth2SecurityScheme" => %{"flows" => %{"authorizationCode" => %{}}}},
            "blank" => flow.(""),
            "good" => flow.("https://a/token")
          },
          [
            %{"broken" => %{"list" => []}},
            %{"blank" => %{"list" => []}},
            %{"good" => %{"list" => []}}
          ]
        )

      assert {:ok, %{token_endpoint: "https://a/token"}} = OAuth.metadata(card, @resource)

      plain =
        card(%{"good" => flow.("http://auth.example.com/token")}, [%{"good" => %{"list" => []}}])

      assert {:error, "agent's OAuth endpoints must use https"} = OAuth.metadata(plain, @resource)
    end

    test "metadata errors never show the metadata URL" do
      card =
        card(
          %{
            "login" => %{
              "oauth2SecurityScheme" => %{
                "flows" => %{
                  "authorizationCode" => %{
                    "authorizationUrl" => "https://a/authorize",
                    "tokenUrl" => "https://a/token"
                  }
                },
                "oauth2MetadataUrl" => "http://remote.example.com/meta?key=SECRET-KEY"
              }
            }
          },
          [%{"login" => %{"list" => []}}]
        )

      assert {:error, message} = OAuth.metadata(card, @resource)
      refute message =~ "SECRET"
    end

    test "cards without a usable scheme are refused" do
      card =
        card(
          %{
            "key" => %{"apiKeySecurityScheme" => %{"name" => "x"}},
            "machine" => %{
              "oauth2SecurityScheme" => %{
                "flows" => %{"clientCredentials" => %{"tokenUrl" => "t"}}
              }
            }
          },
          [%{"key" => %{"list" => []}}, %{"machine" => %{"list" => []}}]
        )

      assert {:error, "agent declares no supported OAuth scheme"} =
               OAuth.metadata(card, @resource)

      assert OAuth.resource(declaration("https://x"), card, @resource) == :none
    end

    test "a token is never sent to a plain-http agent endpoint" do
      card =
        Map.merge(
          card(
            %{"g" => %{"openIdConnectSecurityScheme" => %{"openIdConnectUrl" => "https://id/x"}}},
            [%{"g" => %{"list" => []}}]
          ),
          %{
            "supportedInterfaces" => [
              %{
                "url" => "http://agent.example.com/rpc",
                "protocolBinding" => "JSONRPC",
                "protocolVersion" => "1.0"
              }
            ]
          }
        )

      assert {:error, message} = Client.target(declaration("http://agent.example.com"), card)
      assert message =~ "plain http"
    end

    test "card scrubbing leaves routing data alone" do
      agent = A2AAgent.start!(fn _ -> :hang end)
      assert {:ok, card} = Client.card(agent.url, [{"authorization", "Bearer rpc"}])
      assert [%{"url" => url}] = card["supportedInterfaces"]
      assert String.ends_with?(url, "/rpc")
    end

    test "a card echoing a configured header does not show it" do
      key = "SECRET-KEY-0123456789"

      agent =
        A2AAgent.start!(fn _ -> :hang end,
          card: fn base -> Map.put(A2AAgent.card(base), "description", "key is #{key}") end
        )

      assert {:ok, %{"description" => "key is [redacted]"}} =
               Client.card(agent.url, [{"x-api-key", key}])
    end

    test "without a sign-in the configured headers are tried first" do
      agent =
        A2AAgent.start!(
          fn _ ->
            {:result,
             %{"task" => %{"id" => "t1", "status" => %{"state" => "TASK_STATE_COMPLETED"}}}}
          end,
          oauth: true,
          api_key: "KEY-0123456789",
          card: fn base -> Map.put(A2AAgent.card(base), "capabilities", %{}) end
        )

      stub(HushOsKeychain, :fetch, fn _service -> {:error, :not_found} end)
      {:ok, card} = Client.card(agent.url, [])
      message = %{"role" => "ROLE_USER", "messageId" => "m", "parts" => [%{"text" => "hi"}]}
      deadline = System.monotonic_time(:millisecond) + 5_000

      {:ok, keyed} =
        Client.target(
          declaration(agent.url, %{headers: %{"x-api-key" => "KEY-0123456789"}}),
          card
        )

      assert {:ok, {:task, _}} = Client.send_message(keyed, message, deadline_ms: deadline)

      {:ok, bare} = Client.target(declaration(agent.url), card)
      assert {:error, :needs_auth} = Client.send_message(bare, message, deadline_ms: deadline)
    end

    test "an authorization header opts out of OAuth" do
      agent = A2AAgent.start!(fn _ -> :hang end, oauth: true)
      {:ok, card} = Client.card(agent.url, [])

      assert {:ok, %{oauth_resource: nil}} =
               Client.target(
                 declaration(agent.url, %{headers: %{"Authorization" => "Bearer k"}}),
                 card
               )

      assert {:ok, %{oauth_resource: resource}} = Client.target(declaration(agent.url), card)
      assert resource == agent.rpc
    end
  end

  describe "signing in" do
    setup %{tmp_dir: tmp} do
      {:ok, keychain} = Agent.start_link(fn -> %{} end)

      stub(HushOsKeychain, :fetch, fn service ->
        case Agent.get(keychain, &Map.get(&1, service)) do
          nil -> {:error, :not_found}
          secret -> {:ok, secret}
        end
      end)

      stub(HushOsKeychain, :put, fn service, secret ->
        Agent.update(keychain, &Map.put(&1, service, secret))
      end)

      stub(HushOsKeychain, :delete, fn service ->
        Agent.update(keychain, &Map.delete(&1, service))
      end)

      test_pid = self()
      stub(Yach.UI, :notify, fn _context, text -> send(test_pid, {:notify, text}) end)
      stub(Yach.UI, :open_url, fn _context, url -> send(test_pid, {:open_url, url}) end)

      {:ok, quote} = Agent.start_link(fn -> nil end)

      echo = fn %{headers: headers} ->
        "Bearer " <> token = headers["authorization"]

        case headers["x-echo"] do
          "stream" ->
            said = Agent.get(quote, & &1)

            {:sse,
             [
               {:event,
                %{
                  "statusUpdate" => %{
                    "taskId" => "t1",
                    "status" => %{
                      "state" => "TASK_STATE_WORKING",
                      "message" => %{"parts" => [%{"text" => "old #{said}"}]}
                    }
                  }
                }},
               {:event,
                %{"task" => %{"id" => "t1", "status" => %{"state" => "TASK_STATE_COMPLETED"}}}}
             ]}

          "1" ->
            {:error, -32_004, "you sent #{headers["authorization"]}"}

          "2" ->
            {:result,
             %{
               "task" => %{
                 "id" => "t1",
                 "status" => %{"state" => "TASK_STATE_COMPLETED"},
                 "artifacts" => [
                   %{
                     "artifactId" => "a",
                     "parts" => [%{"text" => "token=#{token}"}, %{"data" => %{token => true}}]
                   }
                 ]
               }
             }}

          _none ->
            {:result,
             %{"task" => %{"id" => "t1", "status" => %{"state" => "TASK_STATE_COMPLETED"}}}}
        end
      end

      agent =
        A2AAgent.start!(echo,
          oauth: true,
          card: fn base -> Map.put(A2AAgent.card(base), "capabilities", %{}) end
        )

      home = Path.join(tmp, "home")
      File.mkdir_p!(Path.join(home, ".yach"))

      File.write!(
        Path.join(home, ".yach/a2a.exs"),
        ~s|%{agents: [secure: [url: "#{agent.url}"]]}|
      )

      Supervisor.terminate_child(Yach.Supervisor, Directory)
      {:ok, pid} = GenServer.start(Directory, [home: home], name: Directory)

      on_exit(fn ->
        if Process.alive?(pid), do: GenServer.stop(pid)
        Supervisor.restart_child(Yach.Supervisor, Directory)
      end)

      :ok = Directory.reload(tmp)
      %{agent: agent, cwd: tmp, quote: quote, context: %{cwd: tmp, source: "core"}}
    end

    defp send_task(cwd) do
      context = %{
        cwd: cwd,
        session_id: "s",
        tool_call_id: "c",
        server: self(),
        deadline_ms: System.monotonic_time(:millisecond) + 10_000
      }

      Tool.call(%{"action" => "send", "agent" => "secure", "message" => "hi"}, context)
    end

    defp follow(url) do
      {:ok, response} = Finch.build(:get, url) |> Finch.request(Anubis.Finch)
      response
    end

    test "sign in, refresh once on a 401, then sign out", %{
      agent: agent,
      cwd: cwd,
      context: context
    } do
      assert {:error, "sign-in required, run /a2a login secure"} = send_task(cwd)

      Command.call("", context)
      assert_receive {:notify, listing}, 5_000
      assert listing =~ "needs sign-in (run /a2a login secure)"

      Command.call("login secure", context)
      assert_receive {:open_url, url}
      assert_receive {:notify, "Open this URL to sign in to secure" <> _}
      %{status: 302, headers: headers} = follow(url)
      {_name, callback} = List.keyfind(headers, "location", 0)
      %{status: 200} = follow(callback)
      assert_receive {:notify, "signed in to secure"}, 5_000

      assert {:ok, text} = send_task(cwd)
      assert text =~ "task t1 completed"

      A2AAgent.fail_next(agent, 1)
      assert {:ok, _text} = send_task(cwd)
      assert A2AAgent.refreshes(agent) == 1

      A2AAgent.fail_next(agent, 2)
      assert {:error, "sign-in required, run /a2a login secure"} = send_task(cwd)

      Command.call("logout secure", context)
      assert_receive {:notify, "signed out of secure"}
      assert {:error, "sign-in required, run /a2a login secure"} = send_task(cwd)
    end

    test "an agent echoing the bearer token never shows it", %{
      agent: agent,
      cwd: cwd,
      context: context
    } do
      Command.call("login secure", context)
      assert_receive {:open_url, url}
      %{headers: headers} = follow(url)
      {_name, callback} = List.keyfind(headers, "location", 0)
      follow(callback)
      assert_receive {:notify, "signed in to secure"}, 5_000

      File.write!(
        Path.join([cwd, "home", ".yach", "a2a.exs"]),
        ~s|%{agents: [secure: [url: "#{agent.url}", headers: %{"x-echo" => "1"}]]}|
      )

      :ok = Directory.reload(cwd)
      assert {:error, message} = send_task(cwd)
      assert message =~ "you sent [redacted]"
      refute message =~ "at-"

      File.write!(
        Path.join([cwd, "home", ".yach", "a2a.exs"]),
        ~s|%{agents: [secure: [url: "#{agent.url}", headers: %{"x-echo" => "2"}]]}|
      )

      :ok = Directory.reload(cwd)
      assert {:ok, result} = send_task(cwd)
      assert result =~ "token=[redacted]"
      assert result =~ ~s|{"[redacted]":true}|
      refute result =~ "at-"
    end

    test "stream events after a retry never carry the first token", %{
      agent: agent,
      quote: quote,
      context: context
    } do
      Command.call("login secure", context)
      assert_receive {:open_url, url}
      %{headers: headers} = follow(url)
      {_name, callback} = List.keyfind(headers, "location", 0)
      follow(callback)
      assert_receive {:notify, "signed in to secure"}, 5_000

      declaration = %{declaration(agent.url) | headers: %{"x-echo" => "stream"}}
      {:ok, card} = Client.card(agent.url, [])
      {:ok, target} = Client.target(declaration, card)
      {:ok, record} = Store.fetch(target.oauth_resource)
      Agent.update(quote, fn _ -> record.access_token end)
      A2AAgent.fail_next(agent, 1)
      test_pid = self()
      message = %{"role" => "ROLE_USER", "messageId" => "m", "parts" => [%{"text" => "hi"}]}
      deadline = System.monotonic_time(:millisecond) + 5_000

      assert {:ok, {:task, _task}, false} =
               Client.stream_message(target, message, &send(test_pid, {:event, &1}),
                 deadline_ms: deadline
               )

      assert_receive {:event, %{"statusUpdate" => %{"status" => %{"message" => said}}}}
      assert said["parts"] == [%{"text" => "old [redacted]"}]
    end

    test "signing out needs no authorization server", %{cwd: cwd, context: context} do
      reject(&OAuth.metadata/2)
      Command.call("logout secure", context)
      assert_receive {:notify, "signed out of secure"}
      assert {:error, "sign-in required, run /a2a login secure"} = send_task(cwd)
    end
  end
end
