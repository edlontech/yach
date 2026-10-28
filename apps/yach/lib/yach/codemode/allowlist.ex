defmodule Yach.Codemode.Allowlist do
  @moduledoc """
  What a codemode script may call: Dune's default allowlist (pure data
  functions, no files, processes or network) plus `Yach.Codemode.Bridge`, the
  only door back into the session.
  """
  use Dune.Allowlist, extend: Dune.Allowlist.Default

  allow(Yach.Codemode.Bridge, only: [:call, :many])
end
