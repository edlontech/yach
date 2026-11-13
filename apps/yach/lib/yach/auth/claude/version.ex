defmodule Yach.Auth.Claude.Version do
  @moduledoc """
  The Claude Code version reported on Claude plan requests, in the
  `user-agent` and in the billing header.

  Anthropic gates newly released models on a minimum Claude Code version and
  rejects older ones with `claude_code_version_too_old`, naming the floor. The
  bundled version is therefore a floor: a version learned from such a
  rejection raises it for the rest of the VM's life.

  `YACH_CLAUDE_CODE_VERSION` overrides both and is sent verbatim. It must be a
  bare `X.Y.Z`, because it is hashed into the billing header and a value real
  Claude Code never sends would not match any client. Check the current
  release with `npm view @anthropic-ai/claude-code dist-tags`; a local
  `claude --version` on the `stable` channel often lags the floor new models
  need.
  """

  @bundled "2.1.323"
  @env "YACH_CLAUDE_CODE_VERSION"
  @floor {__MODULE__, :floor}
  @pattern ~r/^\d+\.\d+\.\d+$/

  @doc "The environment variable that overrides the reported version."
  @spec env() :: String.t()
  def env, do: @env

  @doc "The override from `YACH_CLAUDE_CODE_VERSION`: unset, a valid version, or invalid."
  @spec override() :: :unset | {:ok, String.t()} | {:error, :invalid}
  def override do
    case String.trim(System.get_env(@env) || "") do
      "" -> :unset
      version -> if valid?(version), do: {:ok, version}, else: {:error, :invalid}
    end
  end

  @doc """
  The version to report: a valid override verbatim, otherwise the bundled
  version raised to any learned floor. An invalid override is ignored here;
  `Yach.Provider` refuses the request before it gets this far.
  """
  @spec current() :: String.t()
  def current do
    case override() do
      {:ok, version} -> version
      _unset_or_invalid -> higher(@bundled, :persistent_term.get(@floor, nil))
    end
  end

  @doc "Raises the learned floor to `version`; a lower, equal or malformed version is ignored."
  @spec learn(String.t()) :: :ok
  def learn(version) do
    floor = :persistent_term.get(@floor, nil)

    if valid?(version) and higher(floor || "0.0.0", version) != floor,
      do: :persistent_term.put(@floor, version)

    :ok
  end

  @doc false
  @spec forget() :: :ok
  def forget do
    :persistent_term.erase(@floor)
    :ok
  end

  @doc """
  The higher of two `X.Y.Z` versions, compared numerically. `baseline` wins
  ties and wins when `candidate` is nil or malformed.
  """
  @spec higher(String.t(), String.t() | nil) :: String.t()
  def higher(baseline, candidate) do
    if is_binary(candidate) and valid?(candidate) and parts(candidate) > parts(baseline),
      do: candidate,
      else: baseline
  end

  defp valid?(version), do: Regex.match?(@pattern, version)

  defp parts(version), do: version |> String.split(".") |> Enum.map(&String.to_integer/1)
end
