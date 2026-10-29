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

config :sycophant, :tesla, adapter: {Tesla.Adapter.Quiver, name: Sycophant.Quiver}

# Anubis logs transport details, including resolved MCP headers; secrets must never reach a log.
config :anubis_mcp, log: false

config :yach, Yach.Team,
  depth: 3,
  live: 8,
  generating: 4,
  max_hops: 6,
  sends_per_turn: 5,
  budget_warning: 0.8,
  idle_timeout: :timer.minutes(30)

import_config "db.exs"
import_config "observability.exs"

if config_env() == :test do
  config :yach, plugins_home: Path.join(System.tmp_dir!(), "yach_test_home_#{System.pid()}")
  config :yach, auth_dir: Path.join(System.tmp_dir!(), "yach_test_auth_#{System.pid()}")
  config :yach, load_api_keys: false
end
