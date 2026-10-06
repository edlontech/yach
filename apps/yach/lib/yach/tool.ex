defmodule Yach.Tool do
  @moduledoc """
  A tool callable by the session runtime. `spec/0` returns a Sycophant tool
  with `function: nil` and string-keyed JSON Schema parameters.
  """

  @type context :: %{session_id: String.t(), cwd: Path.t(), tool_call_id: String.t()}
  @callback spec() :: Sycophant.Tool.t()
  @callback call(arguments :: map(), context()) ::
              {:ok, String.t()} | {:error, String.t() | Exception.t()}
end
