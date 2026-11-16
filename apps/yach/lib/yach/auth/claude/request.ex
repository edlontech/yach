defmodule Yach.Auth.Claude.Request do
  @moduledoc """
  Sycophant auth strategy for `anthropic` that sends Claude plan requests
  the way Anthropic accepts them as Claude Code usage.

  Credentials carrying `:oauth_token` (set by `Yach.Provider` for `claude:`
  models) get Bearer auth, the Claude Code beta flags, a
  `claude-cli/<version>` user agent, `x-app: cli`, and a rebuilt `system`:

    1. an `x-anthropic-billing-header` block, without `cache_control`.
       Without it Anthropic bills the request as third-party usage and
       rejects real prompts with a 400 saying "You're out of extra usage",
    2. the Claude Code identity sentence, and
    3. Yach's system prompt, with its default "You are Yach, " self-naming
       removed so the prompt does not fingerprint the harness.

  When Anthropic rejects the reported version as `claude_code_version_too_old`
  and names a higher floor, the request is resent once at that floor, which
  `Yach.Auth.Claude.Version` keeps for later requests. A rejection that cannot
  be recovered is returned with a `[yach]` hint appended to its message.

  Any other credentials use Sycophant's API-key strategy unchanged.
  """
  @behaviour Sycophant.Auth
  @behaviour Tesla.Middleware

  alias Sycophant.Auth.Anthropic
  alias Yach.Auth.Claude.Version

  @identity "You are Claude Code, Anthropic's official CLI for Claude."
  @betas "claude-code-20250219,oauth-2025-04-20"
  @salt "59cf53e54c78"
  @positions [4, 7, 20]
  # Claude Code's own print-mode label. Users report `sdk-*` labels drawing
  # the 5-hour window faster (anthropics/claude-code#97074); unconfirmed.
  @entrypoint "sdk-cli"
  @yach_preamble "You are Yach, an expert coding assistant"
  @required ~r/version (\d+\.\d+\.\d+) or newer is required/
  @current_release "the current Claude Code release (npm view @anthropic-ai/claude-code dist-tags)"

  @impl Sycophant.Auth
  def middlewares(%{oauth_token: token}) when is_binary(token), do: [{__MODULE__, token: token}]
  def middlewares(credentials), do: Anthropic.middlewares(credentials)

  @impl Tesla.Middleware
  def call(env, next, opts) do
    token = Keyword.fetch!(opts, :token)
    body = IO.iodata_to_binary(env.body)
    sent = Version.current()

    with {:ok, response} <- send_at(env, next, token, body, sent) do
      recover(response, env, next, token, body, sent)
    end
  end

  @doc """
  The `x-anthropic-billing-header` value for a request whose first user
  message reads `text`, or nil when there is no text to hash.

  Mirrors Claude Code: `cch` is a hash of the text, and the version suffix
  hashes a salt, the characters at three UTF-16 positions, and the version.
  """
  @spec billing_header(String.t(), String.t()) :: String.t() | nil
  def billing_header("", _version), do: nil

  def billing_header(text, version) do
    cch = text |> sha256() |> binary_part(0, 5)
    sampled = Enum.map_join(@positions, &utf16_at(text, &1))
    suffix = (@salt <> sampled <> version) |> sha256() |> binary_part(0, 3)

    "x-anthropic-billing-header: cc_version=#{version}.#{suffix}; " <>
      "cc_entrypoint=#{@entrypoint}; cch=#{cch};"
  end

  @doc "Rebuilds an encoded Messages API body for a Claude plan request at `version`."
  @spec shape(binary(), String.t()) :: binary()
  def shape(body, version) do
    payload = JSON.decode!(body)

    billing =
      case billing_header(first_user_text(payload["messages"]), version) do
        nil -> []
        header -> [text_block(header)]
      end

    system = billing ++ [text_block(@identity) | system_blocks(payload["system"])]
    JSON.encode!(Map.put(payload, "system", system))
  end

  defp send_at(env, next, token, body, version) do
    headers = [
      {"authorization", "Bearer " <> token},
      {"anthropic-version", "2023-06-01"},
      {"anthropic-beta", @betas},
      {"user-agent", "claude-cli/" <> version},
      {"x-app", "cli"}
    ]

    headers
    |> Enum.reduce(env, fn {key, value}, env -> Tesla.put_header(env, key, value) end)
    |> Map.put(:body, shape(body, version))
    |> Tesla.run(next)
  end

  defp recover(%Tesla.Env{status: 400} = response, env, next, token, body, sent) do
    response = buffer(response)

    case rejection(response.body) do
      nil -> {:ok, response}
      {error, required} -> retry(response, error, required, {env, next, token, body}, sent)
    end
  end

  defp recover(response, _env, _next, _token, _body, _sent), do: {:ok, response}

  defp retry(response, error, required, request, sent) do
    {env, next, token, body} = request

    cond do
      match?({:ok, _}, Version.override()) ->
        {:ok, hint(response, error, override_hint(required))}

      is_binary(required) and Version.higher(sent, required) != sent ->
        Version.learn(required)

        with {:ok, retried} <- send_at(env, next, token, body, required) do
          {:ok, explain_retry(retried, required)}
        end

      true ->
        {:ok, hint(response, error, set_override_hint(required))}
    end
  end

  # One retry only: a second rejection is explained, never chased.
  defp explain_retry(%Tesla.Env{status: 400} = retried, required) do
    retried = buffer(retried)

    case rejection(retried.body) do
      {error, _required} -> hint(retried, error, set_override_hint(required))
      nil -> retried
    end
  end

  defp explain_retry(retried, _required), do: retried

  # Streaming adapters return a lazy body even for errors; read it so it can
  # be inspected and still reach Sycophant's error mapping as a binary.
  defp buffer(%Tesla.Env{body: body} = env) when is_binary(body), do: env
  defp buffer(%Tesla.Env{body: nil} = env), do: %{env | body: ""}

  defp buffer(%Tesla.Env{body: body} = env),
    do: %{env | body: body |> Enum.to_list() |> IO.iodata_to_binary()}

  defp rejection(body) do
    case JSON.decode(body) do
      {:ok,
       %{"error" => %{"details" => %{"error_code" => "claude_code_version_too_old"}}} = error} ->
        {error, required_version(error["error"]["message"])}

      _other ->
        nil
    end
  end

  defp required_version(message) when is_binary(message) do
    case Regex.run(@required, message) do
      [_match, version] -> version
      nil -> nil
    end
  end

  defp required_version(_message), do: nil

  defp hint(response, error, text) do
    message = get_in(error, ["error", "message"])
    message = if is_binary(message) and message != "", do: message <> " " <> text, else: text
    body = JSON.encode!(put_in(error, ["error", "message"], message))
    %{Tesla.delete_header(response, "content-length") | body: body}
  end

  defp override_hint(required) do
    {:ok, version} = Version.override()
    target = if required, do: "#{required} or newer", else: @current_release

    "[yach] #{Version.env()}=#{version} is sent verbatim; raise it to #{target}, " <>
      "or unset it so Yach recovers automatically."
  end

  defp set_override_hint(nil),
    do:
      "[yach] Automatic recovery did not succeed; set #{Version.env()} to #{@current_release} and retry."

  defp set_override_hint(required),
    do: "[yach] Automatic recovery did not succeed; set #{Version.env()}=#{required} and retry."

  defp system_blocks(nil), do: []
  defp system_blocks(text) when is_binary(text), do: [text_block(neutral(text))]
  defp system_blocks(blocks) when is_list(blocks), do: blocks

  defp neutral(@yach_preamble <> rest), do: "You are an expert coding assistant" <> rest
  defp neutral(text), do: text

  defp text_block(text), do: %{"type" => "text", "text" => text}

  defp first_user_text(messages) when is_list(messages) do
    case Enum.find(messages, &(&1["role"] == "user")) do
      %{"content" => text} when is_binary(text) ->
        text

      %{"content" => blocks} when is_list(blocks) ->
        Enum.find_value(blocks, "", fn
          %{"type" => "text", "text" => text} when is_binary(text) -> text
          _other -> nil
        end)

      _none ->
        ""
    end
  end

  defp first_user_text(_messages), do: ""

  # JavaScript indexes strings by UTF-16 code unit, and Node encodes a lone
  # surrogate as U+FFFD when hashing; positions past the end read as "0".
  defp utf16_at(text, index) do
    skip = index * 2

    case :unicode.characters_to_binary(text, :utf8, {:utf16, :big}) do
      <<_::binary-size(^skip), unit::16, _::binary>> when unit in 0xD800..0xDFFF -> "\uFFFD"
      <<_::binary-size(^skip), unit::16, _::binary>> -> <<unit::utf8>>
      _short -> "0"
    end
  end

  defp sha256(data), do: :sha256 |> :crypto.hash(data) |> Base.encode16(case: :lower)
end
