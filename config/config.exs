import Config

config :llm_db,
  custom: %{
    openai: [
      models: %{
        "codex-auto-review" => %{
          name: "Codex Auto Review",
          capabilities: %{
            json: %{schema: true},
            tools: %{enabled: true},
            reasoning: %{enabled: true},
            chat: true,
            embeddings: false,
            rerank: false,
            streaming: %{text: true, tool_calls: false}
          },
          extra: %{
            "constraints" => %{
              "reasoning_effort" => "supported",
              "temperature" => "unsupported",
              "token_limit_key" => "max_completion_tokens"
            },
            "created" => 1_763_007_109,
            "owned_by" => "system",
            "wire" => %{"protocol" => "openai_responses"}
          }
        }
      }
    ]
  }

# `receive_timeout` bounds each wait for the response and then for every
# streamed chunk. Anthropic sends nothing while it buffers a tool argument, so
# a large file write can leave the stream silent for minutes.
# `Yach.Provider.PlanLimits` reads plan usage from response headers.
config :sycophant, :tesla,
  adapter: {Tesla.Adapter.Quiver, name: Sycophant.Quiver, receive_timeout: :timer.minutes(10)},
  middlewares: [Yach.Provider.PlanLimits]

# Anubis logs transport details, including resolved MCP headers; secrets must never reach a log.
config :anubis_mcp, log: false

import_config "db.exs"
import_config "observability.exs"

if config_env() == :test do
  config :yach, plugins_home: Path.join(System.tmp_dir!(), "yach_test_home_#{System.pid()}")
  config :yach, auth_dir: Path.join(System.tmp_dir!(), "yach_test_auth_#{System.pid()}")
  config :yach, load_api_keys: false
end
